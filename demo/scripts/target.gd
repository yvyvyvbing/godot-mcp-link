extends Button


func _ready() -> void:
	flat = true
	mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND


func _draw() -> void:
	var radius: float = min(size.x, size.y) * 0.5
	draw_circle(size * 0.5, radius, Color("#4fc3f7"))
	draw_circle(size * 0.5, radius * 0.72, Color("#7fdcff"))
