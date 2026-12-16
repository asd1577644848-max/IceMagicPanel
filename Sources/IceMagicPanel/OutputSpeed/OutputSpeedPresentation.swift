import Foundation

/// An old successful reading must not masquerade as the current speed after failure.
struct OutputSpeedPresentation {
    let value: Double?
    let transport: String?
    let caption: String

    init(snapshot: OutputSpeedSnapshot?, error: String?, hovering: Bool, now: Date) {
        guard error == nil else {
            value = nil
            transport = nil
            caption = "速度暂不可用"
            return
        }
        let latest = snapshot?.latest(now: now)
        if hovering, let snapshot {
            // Anchor the window to the refresh. Between polls there is no data
            // about requests that may have appeared after checkedAt.
            let reference = min(now, snapshot.checkedAt)
            value = snapshot.average(now: reference)
            transport = snapshot.averageTransport(now: reference)
            caption = "刷新前5分钟均值"
        } else {
            value = latest?.tokensPerSecond
            transport = latest?.transport.rawValue
            if let latest {
                caption = now.timeIntervalSince(latest.date) > 300 ? "上次查询记录" : "最近一笔输出"
            } else {
                caption = "暂无测速记录"
            }
        }
    }
}
