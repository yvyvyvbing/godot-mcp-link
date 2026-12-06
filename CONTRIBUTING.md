# Contributing

Thanks for improving Godot MCP Link.

## Before opening a PR

1. Keep the zero-dependency promise: the plugin must stay pure GDScript, and the bridge must use only the Python standard library.
2. Test against a real Godot project, not only by reading code.
3. Run the bridge self-check:

   ```powershell
   python bridge\godot_mcp_bridge.py --port 9180 --test
   ```

4. Verify the MCP handshake and tool list:

   ```powershell
   python bridge\godot_mcp_bridge.py --port 9180
   ```

   The process speaks NDJSON JSON-RPC over stdio. `initialize` should report the current version, and `tools/list` should return the full tool set.

## Code style

- GDScript: tabs for indentation, typed variables where practical, keep editor operations on the main thread.
- Python: standard library only, no third-party imports, keep the bridge compatible with Python 3.8+.
- User-facing errors should be clear and actionable in Chinese, with the original Godot error preserved.

## Scope

- Editor automation belongs in the plugin (`addons/godot_mcp_link/`).
- MCP protocol adaptation, schemas, and documentation lookup belong in the bridge (`bridge/godot_mcp_bridge.py`).
- Avoid adding destructive file or project operations without an explicit confirmation path.

## License

By contributing, you agree that your contribution is licensed under the MIT License.
