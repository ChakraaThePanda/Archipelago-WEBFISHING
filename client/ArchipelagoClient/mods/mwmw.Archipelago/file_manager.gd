extends Node

const _GAME_CACHE_LOC = "user://ap_data/gamecache.save"
const _GAME_CACHE_TMP = "user://ap_data/gamecache.save.tmp"
const _CONN_CACHE_LOC = "user://ap_data/conncache.save"

var inventory_loc = null
var locations_loc = null
var NetworkManager = null
var _slot_info = null
# game name -> its cached name tables, filled on first lookup
var _names = {}
# game name -> its saved cache line for the current room, read once on connect and decoded on
# first lookup (scanning the multi-MB file per lookup made the game stutter on every chat message)
var _lines = {}
# games whose saved entry turned out to be damaged; they get downloaded again on the next connect
var _bad_games = {}


func create_data_files():
	# inventory_loc/locations_loc aren't known yet at this point (they depend on the seed
	# name and loaded slot respectively, set once a connection/game session actually starts) -
	# save_inventory()/save_locations() create their files on demand once those are set, so
	# only the directories need to exist ahead of time here.
	var file = File.new()
	var dir = Directory.new()
	if not dir.dir_exists("user://ap_data/"):
		dir.make_dir("user://ap_data/")
		file.open(_GAME_CACHE_LOC, File.WRITE)
		file.close()
		file.open(_CONN_CACHE_LOC, File.WRITE)
		file.close()
	if not dir.dir_exists("user://ap_data/seeds/"):
		dir.make_dir("user://ap_data/seeds/")


func get_inventory():
	# if no inventory to be gotten, set with _validate_received_items
	var file = File.new()
	file.open(inventory_loc, File.READ)
	var save_data = JSON.parse(file.get_line())
	file.close()
	if save_data.error == OK:
		return save_data.result
	else:
		return null


func get_locations():
	var file = File.new()
	file.open(locations_loc, File.READ)
	var save_data = JSON.parse(file.get_line())
	file.close()
	if save_data.error == OK:
		return save_data.result
	else:
		return null


func get_name_from_id(slot, id, type):
	var key
	match type:
		"item_id":
			key = "id_to_item"
		"location_id":
			key = "id_to_loc"
		_:
			_out("Invalid type lookup!")
			return "Unknown"

	if _slot_info == null or not _slot_info.has(str(slot)):
		return "Unknown"
	var game = str(_slot_info[str(slot)].game)
	if not _names.has(game):
		if not _lines.has(game):
			# not downloaded yet; not remembered, so it's found once the download finishes
			return "Unknown"
		var parsed = parse_json(_lines[game])
		_lines.erase(game)
		if typeof(parsed) != TYPE_DICTIONARY:
			# damaged entry: download it again on the next connect
			_bad_games[game] = true
			parsed = {}
		_names[game] = parsed
	var names = _names[game]
	if names.has(key) and names[key].has(str(id)):
		return names[key][str(id)]
	return "Unknown"


func _cache_read_path():
	# replacing the cache deletes the old file before renaming the new one in, so if that
	# rename fails the finished temp file is the only copy left
	var file = File.new()
	if file.file_exists(_GAME_CACHE_LOC):
		return _GAME_CACHE_LOC
	if file.file_exists(_GAME_CACHE_TMP):
		return _GAME_CACHE_TMP
	return null


func save_inventory(inventory):
	# guards against UserSave's "_slot_saved" firing (a normal in-game save) before
	# inventory_loc is set, which only happens once a server connection is attempted
	if inventory_loc == null:
		return
	var file = File.new()
	file.open(inventory_loc, File.WRITE)
	file.store_string(to_json(inventory))
	file.close()


func save_locations(locations):
	# same guard as save_inventory() - locations_loc is only set once a game session starts
	if locations_loc == null:
		return
	var file = File.new()
	file.open(locations_loc, File.WRITE)
	file.store_string(to_json(locations))
	file.close()


func reset_locations(slot):
	var path = "user://ap_data/slot" + str(slot) + ".save"
	var dir = Directory.new()
	if dir.file_exists(path):
		dir.remove(path)


func get_connection_cache():
	var file = File.new()
	if not file.file_exists(_CONN_CACHE_LOC):
		return null
	
	file.open(_CONN_CACHE_LOC, File.READ)
	var cache_dict = parse_json(file.get_line())
	file.close()
	
	return cache_dict


func cache_connection_settings(url, port, slot_name):
	var cache_dict = {
		"url": url,
		"port": port,
		"slot_name": slot_name 
	}
	
	var file = File.new()
	file.open(_CONN_CACHE_LOC, File.WRITE)
	file.store_string(to_json(cache_dict))
	file.close()


func cache_game_settings(slot_info):
	_slot_info = slot_info
	_names = {}
	_lines = {}
	var conn_id = NetworkManager.connection_id
	var room_checksums = NetworkManager.datapackage_checksums

	var games = []
	for slot in slot_info:
		var game = slot_info[slot].game
		if not games.has(game):
			games.append(game)

	# keep cached entries whose checksum still matches the room's, so only new or
	# changed games have to be downloaded (some datapackages are several MB)
	var cached_lines = {}
	var path = _cache_read_path()
	if path == _GAME_CACHE_TMP and Directory.new().rename(_GAME_CACHE_TMP, _GAME_CACHE_LOC) == OK:
		# a past swap left only the temp file; move it into place so writing the next temp
		# file can't overwrite the last good copy
		path = _GAME_CACHE_LOC
	var file = File.new()
	if path != null and file.open(path, File.READ) == OK:
		# reading it whole is about 10x faster than get_line() on lines this long
		var lines = file.get_as_text().split("\n", false)
		file.close()
		for line in lines:
			var header = _read_cache_header(line)
			# a complete line ends by closing id_to_loc and the entry itself; anything else was
			# cut off mid-write, so download that game again
			if header == null or not line.ends_with("}}"):
				continue
			var game = header.get("game")
			if games.has(game) and not _bad_games.has(game) and room_checksums.has(game) and header.get("checksum") == room_checksums[game]:
				cached_lines[game] = line
	_lines = cached_lines.duplicate()

	var game_data = {}
	for game in games:
		if cached_lines.has(game):
			continue
		NetworkManager.send_packet('[{"cmd": "GetDataPackage", "games":' + JSON.print([game]) + '}]')
		var datapackage = yield(NetworkManager, "_datapackage_received")
		if conn_id != NetworkManager.connection_id:
			# a newer connection started while we were waiting; it rebuilds the cache itself
			return
		game_data.merge(datapackage.data.games)

	if game_data.empty():
		_out("No need to write to AP game cache.")
		return

	# the downloaded names go straight into memory, so lookups work even if saving fails
	var new_entries = {}
	for game in game_data:
		new_entries[game] = {
			"game": game,
			"checksum": game_data[game].get("checksum", ""),
			"id_to_item": _reverse_dict_str(game_data[game].item_name_to_id),
			"id_to_loc": _reverse_dict_str(game_data[game].location_name_to_id),
		}
		_names[game] = new_entries[game]
		_bad_games.erase(game)

	# write to a temp file and swap it in at the end, so a crash mid-write leaves the old cache
	_out("Writing to AP game cache...")
	if file.open(_GAME_CACHE_TMP, File.WRITE) != OK:
		_out("Couldn't write AP game cache!")
		return
	for game in cached_lines:
		file.store_string(cached_lines[game] + "\n")
	for game in new_entries:
		file.store_string(to_json(new_entries[game]) + "\n")
	file.close()
	if Directory.new().rename(_GAME_CACHE_TMP, _GAME_CACHE_LOC) != OK:
		_out("Couldn't replace AP game cache!")


func _read_cache_header(line):
	# Cache lines are saved with sorted keys, so "checksum" and "game" come before the
	# name tables. Parsing just that prefix avoids decoding multi-MB lines we don't need.
	var cut = line.find(',"id_to_item"')
	var parsed = JSON.parse(line.substr(0, cut) + "}" if cut != -1 else line)
	if parsed.error != OK or typeof(parsed.result) != TYPE_DICTIONARY:
		return null
	return parsed.result


func _reverse_dict_str(dict):
	# Ensures that all keys are strings also (as opposed to floats??)
	var reversed_dict = {}
	for key in dict:
		var value = dict[key]
		reversed_dict[str(value)] = key
	
	return reversed_dict


func _out(text):
	print("APFiles: " + str(text))
