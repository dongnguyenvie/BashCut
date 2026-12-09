import Foundation

/// Timeline interchange exports: the cut handed to another editor.
extension CommandCatalog {
    static let interchangeSpecs: [CommandSpec] = [
        CommandSpec(
            "export.otio", .privileged, "Request an OpenTimelineIO export; the user approves it in the app first.",
            parameters: [outputName, outputDirectory],
            execution: .approval),
        CommandSpec(
            "export.fcpxml", .privileged,
            "Request a Final Cut Pro XML (FCPXML 1.11) export for Final Cut Pro or DaVinci Resolve; the user approves it in "
                + "the app first. Writes the main track as the primary storyline (cuts, gaps, speed as a time map, transitions as "
                + "Cross Dissolve named by kind), other layers on lanes, markers and text as titles; times are exact rational "
                + "seconds. Media is referenced by file URL, not copied.",
            parameters: [outputName, outputDirectory],
            execution: .approval),
    ]
}
