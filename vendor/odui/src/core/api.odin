package odui_core

// §2.4 spells the entity accessors as `odui.read` / `odui.update`. The package
// name is odui_core, so these aliases are the spec-facing names.
read :: proc(cx: ^Context, h: Handle($T)) -> ^T {
	return entity_read(cx, h)
}

update :: proc(app: ^App, h: Handle($T)) -> bool {
	return entity_update(app, h)
}
