import Foundation
import os.signpost

/// 关键路径性能监测。
///
/// 在 Instruments 的 "Points of Interest" instrument 里能看到这些 signpost,
/// begin/end 之间的耗时直接可视化,不需要写日志。Release build 仍生效,开销极低。
enum HUDSignpost {
    static let log = OSLog(subsystem: "com.research.pasteclone", category: .pointsOfInterest)

    /// 一次操作的简易计时:在 begin 时返回 SignpostID,在 end 时传回。
    /// 用法:`let id = HUDSignpost.begin(.hudShow); defer { HUDSignpost.end(.hudShow, id) }`
    static func begin(_ name: Name) -> OSSignpostID {
        let id = OSSignpostID(log: log)
        os_signpost(.begin, log: log, name: name.rawValue, signpostID: id)
        return id
    }

    static func end(_ name: Name, _ id: OSSignpostID) {
        os_signpost(.end, log: log, name: name.rawValue, signpostID: id)
    }

    /// 单点事件(不需要 begin/end 配对)。
    static func event(_ name: Name) {
        os_signpost(.event, log: log, name: name.rawValue)
    }

    struct Name: RawRepresentable {
        let rawValue: StaticString
        init(rawValue: StaticString) { self.rawValue = rawValue }

        static let hudShow = Name(rawValue: "HUD.show")
        static let hudReload = Name(rawValue: "HUD.reload")
        static let cellRender = Name(rawValue: "Cell.render")
        static let thumbnailMake = Name(rawValue: "Image.thumbnail")
        static let searchQuery = Name(rawValue: "Search.query")
        static let captureIngest = Name(rawValue: "Capture.ingest")
    }
}
