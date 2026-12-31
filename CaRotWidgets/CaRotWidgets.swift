import AppIntents
import SwiftUI
import WidgetKit

@main
struct CaRotWidgets: WidgetBundle {
    var body: some Widget {
        CaRotSleepingWidget()
        WakeCaRotControl()
    }
}

struct WakeCaRotControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.kamby.CatRobot.Wake") {
            ControlWidgetButton(action: OpenCaRotIntent()) {
                Label("CaRotを起こす", image: .caRotProfile)
            }
        }
        .displayName("CaRotを起こす")
        .description("充電やロボットの接続を待たずに、CaRotの会話画面を開きます。")
    }
}

/// 寝顔をタップするとアプリが開き、Widget.kind を載せた NSUserActivity が届く。いつでも起こせる入口で、
/// 接続や会話の状態は表示しない。
struct CaRotSleepingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: SleepingCatFace.widgetKind, provider: SleepingProvider()) { _ in
            SleepingWidgetView()
        }
        .configurationDisplayName("CaRotを起こす")
        .description("寝顔をタップすると、CaRotが起きて会話を始めます。")
        .supportedFamilies([.systemSmall, .accessoryRectangular])
    }
}

private struct SleepingWidgetView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        SleepingCatFace(detail: family == .accessoryRectangular ? .compact : .full)
            .containerBackground(.black, for: .widget)
    }
}

private struct SleepingEntry: TimelineEntry {
    let date: Date
}

/// 絵は変わらないので、更新を予約しない。
private struct SleepingProvider: TimelineProvider {
    func placeholder(in context: Context) -> SleepingEntry { SleepingEntry(date: .now) }

    func getSnapshot(in context: Context, completion: @escaping (SleepingEntry) -> Void) {
        completion(SleepingEntry(date: .now))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<SleepingEntry>) -> Void) {
        completion(Timeline(entries: [SleepingEntry(date: .now)], policy: .never))
    }
}
