import Foundation

extension Config {
    /// Replace only the key token. Reject changes that would expose a shadowed binding or affect another mode.
    public static func rebind(_ source: String, mode: String, from old: KeyCombo, to input: String) throws -> String {
        let config = parse(source)
        let spec = input.trimmingCharacters(in: .whitespaces)
        func error(_ reason: String) -> NSError {
            NSError(domain: "Panespace.Shortcut", code: 1, userInfo: [NSLocalizedDescriptionKey: reason])
        }
        guard !spec.contains(where: { $0.isWhitespace }), let key = KeyCombo.parse(spec),
              !key.modifiers.contains(.fn) || !Keys.fnByNature.contains(key.keyCode) else {
            throw error("Enter a valid shortcut such as fn+tab or ctrl+shift+space.")
        }
        guard let line = config.bindingLines[mode]?[old], let command = config.modes[mode]?[old] else {
            throw error("This binding has no editable source line.")
        }
        if key == old { return source }
        guard config.modes[mode]?[key] == nil else { throw error("That shortcut is already used in this mode.") }
        if mode == "default" && key.modifiers.subtracting(.shift).isEmpty && key.keyCode != Keys.fnCode {
            throw error("Include a modifier such as ctrl or alt so typing stays available in other apps.")
        }
        var lines = source.components(separatedBy: .newlines)
        let pattern = #"(?i)^\s*bindsym\s+(?:--\S+\s+)*(\S+)"#
        let original = lines[line]
        guard let match = try NSRegularExpression(pattern: pattern).firstMatch(in: original, range: NSRange(original.startIndex..., in: original)),
              let range = Range(match.range(at: 1), in: original) else {
            throw error("Use Edit Config for numeric key codes or multiline bindings.")
        }
        lines[line].replaceSubrange(range, with: spec)
        let result = lines.joined(separator: "\n")
        var expected = config.modes
        expected[mode]?[old] = nil
        expected[mode]?[key] = command
        let verified = parse(result)
        guard verified.modes == expected, verified.warnings == config.warnings else {
            throw error("This edit would affect another binding. Use Edit Config to resolve it.")
        }
        return result
    }
}
