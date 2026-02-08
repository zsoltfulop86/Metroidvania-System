extends Area2D

var _spin_in_progress: bool

func _ready() -> void:
	var game = Game.get_singleton()
	if not game:
		return

	game.dice_generation_started.connect(_on_dice_generation_started)
	game.dice_generation_finished.connect(_on_dice_generation_finished)
	_update_gate_state()

func _exit_tree() -> void:
	var game = Game.get_singleton()
	if not game:
		return

	if game.dice_generation_started.is_connected(_on_dice_generation_started):
		game.dice_generation_started.disconnect(_on_dice_generation_started)
	if game.dice_generation_finished.is_connected(_on_dice_generation_finished):
		game.dice_generation_finished.disconnect(_on_dice_generation_finished)

func _on_body_entered(body: Node2D) -> void:
	if not body.is_in_group(&"player"):
		return
	if _spin_in_progress:
		return

	var game = Game.get_singleton()
	if game.is_dice_generation_running():
		return

	var room_instance = MetSys.get_current_room_instance()
	if not room_instance:
		return

	_spin_in_progress = true
	_update_gate_state()

	%DiceAnimator.play(&"Spin")
	%DiceAnimator.speed_scale = 0.0

	var source_coords = Vector3i(room_instance.get_base_coords().x, room_instance.get_base_coords().y, room_instance.get_layer())
	var started = game.request_dice_generation(source_coords)
	if not started:
		_spin_in_progress = false
		_update_gate_state()
		return

	var tween = create_tween()
	tween.tween_property(%DiceAnimator, ^"speed_scale", 4.0, 4.0)
	tween.tween_interval(randf_range(1.0, 2.0))
	tween.tween_property(%DiceAnimator, ^"speed_scale", 0.0, 2.0)

	await tween.finished
	_spin_in_progress = false
	_update_gate_state()

func _on_dice_generation_started() -> void:
	_update_gate_state()

func _on_dice_generation_finished(_success: bool) -> void:
	_update_gate_state()

func _update_gate_state() -> void:
	var game = Game.get_singleton()
	if not game:
		%Gate.enabled = true
		return

	var gate_closed = _spin_in_progress or game.is_dice_generation_running() or game.generated_rooms.is_empty()
	%Gate.enabled = gate_closed
