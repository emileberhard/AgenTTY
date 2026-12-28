nonisolated enum AgenTTYGhosttyConfig {
    static func settings(theme: String) -> [String] {
        [
            "theme=\(theme)",
            "cursor-style=bar",
            "window-padding-x=2",
            "window-padding-y=2",
            "window-padding-balance=true",
            "window-padding-color=background",
        ]
    }
}
