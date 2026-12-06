extends Control

@onready var target: Button = $Target
@onready var score_label: Label = $ScoreLabel

var score := 0


func _ready() -> void:
	target.pressed.connect(_on_target_pressed)
	$ResetButton.pressed.connect(_on_reset_pressed)
	_place_target()
	print("DEMO_READY")


func _on_target_pressed() -> void:
	score += 1
	score_label.text = "得分：%d" % score
	_place_target()


func _on_reset_pressed() -> void:
	score = 0
	score_label.text = "得分：0"
	_place_target()


func _place_target() -> void:
	var max_x: float = max(20.0, size.x - target.size.x - 20.0)
	var max_y: float = max(120.0, size.y - target.size.y - 20.0)
	target.position = Vector2(randf_range(20.0, max_x), randf_range(120.0, max_y))
