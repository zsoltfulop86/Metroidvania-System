# This is the main script of the game. It manages the current map and some other stuff.
extends "res://addons/MetroidvaniaSystem/Template/Scripts/MetSysGame.gd"
class_name Game

const SaveManager = preload("res://addons/MetroidvaniaSystem/Template/Scripts/SaveManager.gd")
const SAVE_PATH = "user://example_save_data.sav"
const GENERATED_MAP_PREFIX = "GEN"
const DICE_GENERATED_ROOM_COUNT = 10
const DICE_OUTWARD_DIR = MetroidvaniaSystem.R

# Helper for translating direction constants to vectors.
const FWD = { MetroidvaniaSystem.R: Vector2i.RIGHT, MetroidvaniaSystem.D: Vector2i.DOWN, MetroidvaniaSystem.L: Vector2i.LEFT, MetroidvaniaSystem.U: Vector2i.UP }

# The game starts in this map. Uses special annotation that enabled dedicated inspector plugin.
@export_file("room_link") var starting_map: String

# Number of collected collectibles. Setting it also updates the counter.
var collectibles: int:
	set(count):
		collectibles = count
		%CollectibleCount.text = "%d/7" % count

# The coordinates of generated rooms. MetSys does not keep this list, so it needs to be done manually.
var generated_rooms: Array[Vector3i]
# The typical array of game events. It's supplementary to the storable objects.
var events: Array[String]
# For Custom Runner integration.
var custom_run: bool
# See LoopScript.
var loop: String
# Dice generation thread, so generation continues even when DiceRoom scene unloads.
var _dice_generation_thread: Thread
var _dice_generation_in_progress: bool
var _dice_generation_run_id: int

signal dice_generation_started
signal dice_generation_finished(success: bool)

func _ready() -> void:
	# A trick for static object reference (before static vars were a thing).
	get_script().set_meta(&"singleton", self)
	# Make sure MetSys is in initial state.
	# Does not matter in this project, but normally this ensures that the game works correctly when you exit to menu and start again.
	MetSys.reset_state()
	# Assign player for MetSysGame.
	set_player($Player)
	set_process(false)

	if FileAccess.file_exists(SAVE_PATH):
		# If save data exists, load it using MetSys SaveManager.
		var save_manager = SaveManager.new()
		save_manager.load_from_text(SAVE_PATH)
		# Assign loaded values.
		collectibles = save_manager.get_value("collectible_count")
		generated_rooms.assign(save_manager.get_value("generated_rooms"))
		events.assign(save_manager.get_value("events"))
		player.abilities.assign(save_manager.get_value("abilities"))

		if not custom_run:
			var loaded_starting_map: String = save_manager.get_value("current_room")
			if not loaded_starting_map.is_empty(): # Some compatibility problem.
				starting_map = loaded_starting_map
	else:
		# If no data exists, set empty one.
		MetSys.set_save_data()

	# Initialize room when it changes.
	room_loaded.connect(init_room, CONNECT_DEFERRED)
	# Load the starting room.
	load_room(starting_map)

	# Find the save point and teleport the player to it, to start at the save point.
	var start = map.get_node_or_null(^"SavePoint")
	if start and not custom_run:
		player.position = start.position

	# Add module for room transitions.
	add_module("RoomTransitions.gd")
	# You can enable alternate transition effect by using this module instead.
	#add_module("ScrollingRoomTransitions.gd")

	# Reset position tracking (feature specific to this project).
	await get_tree().physics_frame
	reset_map_starting_coords.call_deferred()

	# Make sure minimap is at correct position (required for themes to work correctly).
	%Minimap.set_offsets_preset(Control.PRESET_TOP_RIGHT, Control.PRESET_MODE_MINSIZE, 8)

func _exit_tree() -> void:
	if _dice_generation_thread:
		if _dice_generation_thread.is_alive():
			_dice_generation_thread.wait_to_finish()
		_dice_generation_thread = null

# Debugging helper. Press F2 to quickly reload game.
func _input(event: InputEvent) -> void:
	var k = event as InputEventKey
	if k and k.pressed and k.keycode == KEY_F2:
		var cr: Script
		# CustomRunner can't be used directly, since the addon is optional.
		if ResourceLoader.exists("res://addons/CustomRunner/CustomRunner.gd"):
			cr = load("res://addons/CustomRunner/CustomRunner.gd")

		if cr and cr.is_custom_running():
			get_tree().change_scene_to_file.call_deferred("res://SampleProject/CustomRunnerIntegration/CustomStart.tscn")
		else:
			get_tree().reload_current_scene()

func _process(_delta: float) -> void:
	if not _dice_generation_thread:
		set_process(false)
		return

	if _dice_generation_thread.is_alive():
		return

	var result = _dice_generation_thread.wait_to_finish()
	_dice_generation_thread = null
	set_process(false)

	var success = false
	if result is Dictionary:
		success = _commit_generated_rooms(result)
	else:
		push_error("Dice generation failed: invalid result returned from thread.")

	_dice_generation_in_progress = false
	dice_generation_finished.emit(success)

# Returns this node from anywhere.
static func get_singleton() -> Game:
	return (Game as Script).get_meta(&"singleton", null) as Game

# Save game using MetSys SaveManager.
func save_game():
	var save_manager = SaveManager.new()
	save_manager.set_value("collectible_count", collectibles)
	save_manager.set_value("generated_rooms", generated_rooms)
	save_manager.set_value("events", events)
	save_manager.set_value("current_room", MetSys.get_current_room_id())
	save_manager.set_value("abilities", player.abilities)
	save_manager.save_as_text(SAVE_PATH)

func reset_map_starting_coords():
	$UI/MapWindow.reset_starting_coords()

func init_room():
	MetSys.get_current_room_instance().adjust_camera_limits($Player/Camera2D)
	player.on_enter()

	# Initializes MetSys.get_current_coords(), so you can use it from the beginning.
	if MetSys.last_player_position.x == Vector2i.MAX.x:
		MetSys.set_player_position(player.position)

func is_dice_generation_running() -> bool:
	return _dice_generation_in_progress

func request_dice_generation(dice_room_coords: Vector3i, exit_direction = DICE_OUTWARD_DIR) -> bool:
	if _dice_generation_in_progress:
		return false

	_clear_generated_rooms(dice_room_coords.z)
	_dice_generation_run_id = Time.get_ticks_usec()

	var blocked_cells = _get_blocked_cells_for_layer(dice_room_coords.z)
	_dice_generation_thread = Thread.new()
	var err = _dice_generation_thread.start(_generate_dice_layout.bind(dice_room_coords, exit_direction, DICE_GENERATED_ROOM_COUNT, blocked_cells))
	if err != OK:
		_dice_generation_thread = null
		push_error("Could not start dice generation thread. Error %s." % err)
		return false

	_dice_generation_in_progress = true
	set_process(true)
	dice_generation_started.emit()
	return true

func _clear_generated_rooms(layer: int = -1):
	var coords_to_destroy: Array[Vector3i]
	coords_to_destroy.assign(generated_rooms)

	for coords in MetSys.map_data.custom_cells:
		if layer != -1 and coords.z != layer:
			continue

		var cell = MetSys.map_data.get_cell_at(coords)
		if not cell:
			continue

		var scene = cell.get_assigned_scene()
		if not scene.begins_with(GENERATED_MAP_PREFIX):
			continue

		if coords not in coords_to_destroy:
			coords_to_destroy.append(coords)

	for coords in coords_to_destroy:
		var cell = MetSys.map_data.get_cell_at(coords)
		if not cell:
			continue

		var override = cell.get_override()
		if override and override.custom_cell_coords != Vector3i.MAX:
			override.destroy()

	generated_rooms.clear()

func _get_blocked_cells_for_layer(layer: int) -> Dictionary:
	var blocked_cells: Dictionary
	for coords in MetSys.map_data.cells:
		if coords.z == layer:
			blocked_cells[Vector2i(coords.x, coords.y)] = true
	return blocked_cells

# Thread method: generate only lightweight grid data. Cell creation must happen on main thread.
func _generate_dice_layout(dice_room_coords: Vector3i, exit_direction: int, room_count: int, blocked_cells: Dictionary) -> Dictionary:
	Thread.set_thread_safety_checks_enabled(false)

	var result = {"source_coords": dice_room_coords, "cells": []}
	var start = Vector2i(dice_room_coords.x, dice_room_coords.y) + FWD[exit_direction]
	if blocked_cells.has(start):
		return result

	var grid: Dictionary[Vector2i, int]
	var distance_grid: Dictionary[Vector2i, int]

	grid[start] = 1 << ((exit_direction + 2) % 4)
	distance_grid[start] = 0

	var rng = RandomNumberGenerator.new()
	rng.randomize()
	var outward: Vector2i = FWD[exit_direction]
	var attempts = 0
	var max_attempts = room_count * 200

	while grid.size() < room_count and attempts < max_attempts:
		attempts += 1

		var positions: Array[Vector2i]
		positions.assign(grid.keys())
		var pos: Vector2i = positions[rng.randi_range(0, positions.size() - 1)]

		var go = rng.randi_range(0, 3)
		var next: Vector2i = pos + FWD[go]

		var delta = next - start
		if delta.x * outward.x + delta.y * outward.y < 0:
			continue
		if blocked_cells.has(next):
			continue
		if next in grid:
			continue
		if grid[pos] & (1 << go):
			continue

		grid[pos] |= 1 << go
		grid[next] = 1 << ((go + 2) % 4)
		distance_grid[next] = distance_grid[pos] + 1

	var collectible_pos = start
	for pos in distance_grid:
		if distance_grid[pos] > distance_grid[collectible_pos]:
			collectible_pos = pos

	var ordered_cells: Array[Vector2i]
	ordered_cells.assign(grid.keys())
	ordered_cells.sort_custom(func(a: Vector2i, b: Vector2i) -> bool:
		if a.x == b.x:
			return a.y < b.y
		return a.x < b.x
	)

	var cells: Array[Dictionary]
	for pos in ordered_cells:
		cells.append({
			"coords": Vector3i(pos.x, pos.y, dice_room_coords.z),
			"exits": grid[pos],
			"collectible": pos == collectible_pos,
		})

	result["cells"] = cells
	return result

func _commit_generated_rooms(data: Dictionary) -> bool:
	var source_coords: Vector3i = data.get("source_coords", Vector3i.MAX)
	var cells: Array = data.get("cells", [])
	if cells.is_empty():
		return false

	var dice_cell_data = MetSys.map_data.get_cell_at(source_coords)
	if not dice_cell_data:
		push_error("Dice generation failed: source cell %s does not exist." % source_coords)
		return false

	var builder = MetSys.get_map_builder()
	generated_rooms.clear()
	var generated_index = 0

	for payload in cells:
		if not (payload is Dictionary):
			continue

		var coords: Vector3i = payload.get("coords", Vector3i.MAX)
		var exits: int = payload.get("exits", 0)
		var has_collectible: bool = payload.get("collectible", false)

		if coords == Vector3i.MAX:
			continue

		var cell = builder.create_cell(coords)
		generated_rooms.append(coords)
		cell.color = dice_cell_data.color

		for i in 4:
			if exits & (1 << i):
				cell.borders[i] = 1
			else:
				cell.borders[i] = 0
			cell.border_colors[i] = dice_cell_data.border_colors[i]

		# Build fake path used by _load_room() for procedural Junction instances.
		var fake_path = "/".join([GENERATED_MAP_PREFIX, str(_dice_generation_run_id), str(generated_index), str(exits), str(has_collectible)])
		generated_index += 1
		cell.set_assigned_scene(fake_path)

	builder.update_map()
	return not generated_rooms.is_empty()

# Customized load function that handles maps generated in Dice.tscn and loops in LoopRoom.tscn.
func _load_room(path: String) -> Node:
	if not path.begins_with(GENERATED_MAP_PREFIX):
		# See LoopScript.
		if not loop.is_empty():
			path = loop
			loop = ""
		return super(path)

	# Base scene that will be customized (Junction.tscn).
	var prototype = preload("uid://bikgu4uxf7vxt").instantiate()
	prototype.scene_file_path = path

	var config = path.split("/")
	if config.size() < 4:
		push_error("Generated room path has invalid format: %s" % path)
		return prototype

	# Assign values to the scene (see the script in Junction.tscn).
	prototype.exits = config[config.size() - 2].to_int()
	prototype.has_collectible = config[config.size() - 1] == "true"
	# Apply the values. It has to happen before the scene enters tree.
	prototype.apply_config()

	return prototype
