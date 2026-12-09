import BashCutAutomation
import BashCutEditor
import BashCutProject
import Foundation
import Testing

/// The `batch` and batch-fix commands' argument parsing, approval prompts and presets listing (#695).
struct BatchEditTests {
    func arguments(_ text: String) throws -> CommandArguments {
        CommandArguments(try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)).object)
    }

    func code(_ body: () throws -> Void) -> Int? {
        do { try body() } catch let failure as RPCFailure { return failure.code } catch { return nil }
        return nil
    }

    let pipeline = BatchPipeline(
        name: "Shorts", inputs: [BatchInput(path: "/in/a.mov")],
        steps: [BatchStep("captions.generate", label: "Captions"), BatchStep("export")], onFailure: .stop)

    @Test("A pipeline comes from pipeline or a preset, never both, with inputs replacing its own")
    func pipelineSource() throws {
        let given = try arguments(
            #"{"pipeline":{"inputs":[{"path":"/x.mov"}],"steps":[{"action":"export"}]},"inputs":" /a.mov, ,/b.mov"}"#)
        let fromJSON = try BatchEdit.pipeline(given) { _ in Issue.record("no preset load"); return pipeline }
        #expect(fromJSON.inputs.map(\.path) == ["/a.mov", "/b.mov"])
        #expect(fromJSON.steps.map(\.action) == ["export"])
        var loaded: String?
        let fromPreset = try BatchEdit.pipeline(try arguments(#"{"preset":"Shorts"}"#)) { name in
            loaded = name
            return pipeline
        }
        #expect(loaded == "Shorts" && fromPreset == pipeline)
        #expect(code { _ = try BatchEdit.pipeline(try arguments("{}")) { _ in pipeline } } == -32602)
        #expect(code {
            _ = try BatchEdit.pipeline(try arguments(#"{"preset":"a","pipeline":{}}"#)) { _ in pipeline }
        } == -32602)
        #expect(code { _ = try BatchEdit.pipeline(try arguments(#"{"pipeline":{"steps":[]}}"#)) { _ in pipeline } } == -32602)
        #expect(code { _ = try BatchEdit.pipeline(try arguments(#"{"preset":"gone"}"#)) { throw ProjectError.invalid($0) } }
            == -32602)
    }

    @Test("Base, and leaving the open project: save, discard, or refuse when it has unsaved changes")
    func leave() throws {
        #expect(BatchEdit.base(try arguments(#"{"base":"/p"}"#))?.path == "/p")
        #expect(BatchEdit.base(try arguments("{}")) == nil)
        #expect(try BatchEdit.leave(try arguments(#"{"saveCurrent":true}"#), dirty: true) == ["saveCurrent": .bool(true)])
        #expect(try BatchEdit.leave(try arguments(#"{"discardCurrent":true}"#), dirty: true)
            == ["discardCurrent": .bool(true)])
        #expect(try BatchEdit.leave(try arguments("{}"), dirty: false).isEmpty)
        #expect(code { _ = try BatchEdit.leave(try arguments("{}"), dirty: true) } == -32602)
    }

    @Test("The run approval lists items, numbered steps, the failure policy, the folder and the exports")
    func approval() {
        let items = [
            BatchItemSource(name: "a", url: URL(fileURLWithPath: "/in/a.mov"), kind: .file),
            BatchItemSource(name: "b", url: URL(fileURLWithPath: "/p/b"), kind: .project),
        ]
        let prompt = BatchEdit.approvalArguments(pipeline, items: items, exports: ["tiktok", "reels"])
        #expect(prompt["items"] == "2: 1 new from files, 1 existing projects")
        #expect(prompt["steps"] == "1. Captions · 2. export")
        #expect(prompt["on failure"] == "stop the batch")
        #expect(prompt["pipeline"] == "Shorts")
        #expect(prompt["new projects in"] == "the projects folder")
        #expect(prompt["exports per item"] == "tiktok, reels")
        let projects = BatchEdit.approvalArguments(
            BatchPipeline(inputs: [], steps: []), items: [items[1]], exports: [])
        #expect(projects["new projects in"] == nil && projects["exports per item"] == nil && projects["pipeline"] == nil)
        #expect(projects["on failure"] == "skip the item")
    }

    @Test("A retry runs the items given (1-based) when retryable, else every retryable one")
    func retry() throws {
        #expect(try BatchEdit.retryItems(try arguments("{}"), retryable: [1, 3], batch: "b") == [1, 3])
        #expect(try BatchEdit.retryItems(try arguments(#"{"items":"4, 2"}"#), retryable: [1, 3], batch: "b") == [3, 1])
        #expect(code { _ = try BatchEdit.retryItems(try arguments(#"{"items":"1"}"#), retryable: [1, 3], batch: "b") }
            == -32602)
        #expect(code { _ = try BatchEdit.retryItems(try arguments(#"{"items":"x"}"#), retryable: [1], batch: "b") }
            == -32602)
        let prompt = BatchEdit.retryApprovalArguments(
            batch: "batch-1", pipeline: pipeline, names: ["a", "b", "c", "d", "e", "f", "g"])
        #expect(prompt["batch"] == "batch-1 (Shorts)")
        #expect(prompt["items"] == "7: a, b, c, d, e +2")
        #expect(BatchEdit.retryApprovalArguments(batch: "b", pipeline: BatchPipeline(inputs: [], steps: []), names: ["a"])
            == ["batch": "b", "items": "1: a", "steps": ""])
    }

    @Test("Presets are checked with an input, saved named and without inputs unless kept, and listed")
    func presets() throws {
        #expect(BatchEdit.presetCheckCopy(BatchPipeline(inputs: [], steps: [])).inputs.map(\.path) == ["/"])
        #expect(BatchEdit.presetCheckCopy(pipeline).inputs == pipeline.inputs)
        let given = pipeline.json
        let saved = try BatchEdit.presetToSave(given, arguments: try arguments(#"{"name":"Renamed"}"#))
        #expect(saved.name == "Renamed" && saved.inputs.isEmpty)
        let kept = try BatchEdit.presetToSave(given, arguments: try arguments(#"{"keepInputs":true}"#))
        #expect(kept.name == "Shorts" && kept.inputs.map(\.path) == ["/in/a.mov"])
        let relative = try BatchPipeline(inputs: [BatchInput(path: "clips/a.mov")], steps: []).json
        let resolved = try BatchEdit.presetToSave(relative, arguments: try arguments(#"{"keepInputs":true,"base":"/p"}"#))
        #expect(resolved.inputs.map(\.path) == ["/p/clips/a.mov"])

        let listed = BatchEdit.presetsJSON([pipeline], folder: URL(fileURLWithPath: "/presets"))
        #expect(listed.object["folder"] == .string("/presets"))
        let row = listed.object["presets"]?.array.first?.object ?? [:]
        #expect(row["name"] == .string("Shorts") && row["inputs"] == .integer(1))
        #expect(row["steps"] == .array([.string("Captions"), .string("export")]))
    }

    @Test("Caption replace and style read their arguments; style must be an object and none clears word style")
    func captions() throws {
        let replace = try BatchEdit.captionReplace(try arguments(#"{"find":"colour","with":"color","matchCase":true}"#))
        #expect(replace == CaptionReplace(find: "colour", replacement: "color", matchCase: true, wholeWord: true))
        #expect(try BatchEdit.captionReplace(try arguments(#"{"find":"a","wholeWord":false}"#)).wholeWord == false)
        #expect(try BatchEdit.captionReplace(try arguments(#"{"find":"a"}"#)).replacement == "")
        #expect(code { _ = try BatchEdit.captionReplace(try arguments("{}")) } != nil)

        let style = try BatchEdit.captionStyle(try arguments(#"{"style":{"size":40},"wordStyle":"none"}"#))
        #expect(style.style == ["size": .integer(40)] && style.wordStyle == .null)
        let karaoke = try BatchEdit.captionStyle(try arguments(#"{"style":null,"wordStyle":"karaoke"}"#))
        #expect(karaoke.style == nil && karaoke.wordStyle == .string("karaoke"))
        #expect(try BatchEdit.captionStyle(try arguments("{}")).wordStyle == nil)
        #expect(code { _ = try BatchEdit.captionStyle(try arguments(#"{"style":"big"}"#)) } == -32602)
    }
}
