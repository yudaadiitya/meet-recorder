import Testing
@testable import RecorderCore

@Test func mcpLaunchQuotesPathsWithSpacesAndPassesTheEnvironment() {
    let launch = MCPLaunch(uv: "/opt/homebrew/bin/uv", project: "/Applications/MeetRecorder.app/Contents/Resources/worker",
                           venv: "/Users/a/Library/Application Support/MeetRecorder/venv", edition: "personal", includePrivate: false)
    #expect(launch.claudeCode.contains("claude mcp add --scope user meetrecorder -e 'MEETREC_EDITION=personal' -e 'UV_PROJECT_ENVIRONMENT=/Users/a/Library/Application Support/MeetRecorder/venv' -- '/opt/homebrew/bin/uv' 'run'"))
    #expect(launch.codex.contains("codex mcp add meetrecorder --env 'MEETREC_EDITION=personal'"))
    #expect(launch.arguments.last == "mcp")
    #expect(launch.json.contains("\"meetrecorder\"") && launch.json.contains("Application Support/MeetRecorder/venv"))
    let withPrivate = MCPLaunch(uv: "uv", project: "/w", venv: nil, edition: "full", includePrivate: true)
    #expect(withPrivate.arguments.last == "--include-private" && withPrivate.environment == ["MEETREC_EDITION": "full"])
    #expect(MCPLaunch.quote("it's") == "'it'\\''s'")
}
