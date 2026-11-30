import AppKit
import DualDockCore
import SwiftUI

extension ToolWeatherReading {
    var degrees: String { temperature.formatted(.number.precision(.fractionLength(0))) + "°" }

    func condition(in localize: AppLanguage) -> (symbol: String, text: String) {
        switch code {
        case -2: return ("cloud.sleet.fill", localize("雨夹雪", "Sleet"))
        case 0: return ("sun.max.fill", localize("晴", "Clear"))
        case 1...2: return ("cloud.sun.fill", localize("局部多云", "Partly cloudy"))
        case 3: return ("cloud.fill", localize("阴", "Overcast"))
        case 45, 48: return ("cloud.fog.fill", localize("雾", "Fog"))
        case 51...57: return ("cloud.drizzle.fill", localize("毛毛雨", "Drizzle"))
        case 61...67, 80...82: return ("cloud.rain.fill", localize("雨", "Rain"))
        case 71...77, 85...86: return ("cloud.snow.fill", localize("雪", "Snow"))
        case 95...99: return ("cloud.bolt.rain.fill", localize("雷阵雨", "Thunderstorms"))
        default: return ("cloud.fill", localize("天气", "Weather"))
        }
    }
}

/// The saved shelf and the layout editor render the same face, without launching an action.
struct StandardToolFace: View {
    @Environment(\.dualDockLanguage) private var localize
    let card: ShelfLayout.Card
    @ObservedObject var data: ToolDataService
    let cityName: String?
    let span: Int
    let horizontal: Bool

    var body: some View {
        GeometryReader { geometry in
            let compact = span == 1 || (horizontal ? geometry.size.width < 60 : geometry.size.height < 56)
            let row = horizontal && !compact
            let layout = row ? AnyLayout(HStackLayout(spacing: 6)) : AnyLayout(VStackLayout(spacing: 2))
            layout {
                artwork(compact: compact)
                if !compact {
                    VStack(alignment: row ? .leading : .center, spacing: 1) {
                        Text(title).font(ToolCardStyle.faceValue).lineLimit(row ? 1 : 2)
                        if min(geometry.size.width, geometry.size.height) >= 35, !subtitle.isEmpty {
                            Text(subtitle).font(ToolCardStyle.faceCaption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                } else if card.kind == .weather, case .conditions(let reading, _) = data.weather {
                    Text(reading.degrees).font(ToolCardStyle.compactValue).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: row ? .leading : .center)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(card.title)
        .accessibilityValue(title == card.title ? subtitle : [title, subtitle].filter { !$0.isEmpty }.joined(separator: " · "))
        .help([title, subtitle].filter { !$0.isEmpty }.joined(separator: " · "))
    }

    @ViewBuilder private func artwork(compact: Bool) -> some View {
        if card.kind == .launcher, let entry = card.destination, entry.kind == .application, let url = entry.url {
            Image(nsImage: DockToolArtwork.icon(at: url)).resizable().aspectRatio(contentMode: .fit)
                .frame(width: 23, height: 23)
        } else {
            Image(systemName: symbol)
                .font(.system(size: compact ? ToolCardStyle.compactSymbolSize : ToolCardStyle.symbolSize, weight: .medium))
                .foregroundStyle(tint)
        }
    }

    private var tint: Color {
        switch card.kind {
        case .calendar: return .orange
        case .weather: return .cyan
        default: return .accentColor
        }
    }

    private var symbol: String {
        switch card.kind {
        case .weather:
            if case .conditions(let value, _) = data.weather { return value.condition(in: localize).symbol }
            return "cloud.sun.fill"
        default:
            return card.symbol
        }
    }

    private var title: String {
        switch card.kind {
        case .weather:
            if case .conditions(let value, _) = data.weather { return value.degrees + "  " + value.city.name }
            return cityName ?? localize("设置城市", "Choose City")
        case .calendar:
            if case .upcoming(let event, _, _) = data.calendar { return event }
            return Date.now.formatted(.dateTime.month().day().locale(Locale(identifier: localize.rawValue)))
        default: return card.title
        }
    }

    private var subtitle: String {
        switch card.kind {
        case .weather:
            switch data.weather {
            case .noCity: return localize("选择城市", "Choose a city")
            case .loading: return localize("更新中…", "Updating…")
            case .unavailable: return localize("天气暂不可用", "Weather unavailable")
            case .conditions(let reading, let stale):
                return stale ? localize("上次天气", "Last update") : reading.condition(in: localize).text
            }
        case .calendar:
            switch data.calendar {
            case .notDetermined: return localize("连接日历", "Connect calendars")
            case .denied: return localize("需要日历权限", "Calendar access needed")
            case .empty: return localize("未来 7 天无日程", "No events in 7 days")
            case .unavailable: return localize("日历暂不可用", "Calendar unavailable")
            case .upcoming(_, let start, let allDay):
                let locale = Locale(identifier: localize.rawValue)
                let day = start.formatted(.dateTime.weekday(.abbreviated).locale(locale))
                if allDay { return day + " · " + localize("全天", "All day") }
                let time = start.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale))
                return Calendar.current.isDateInToday(start) || !horizontal ? time : day + " " + time
            }
        case .launcher:
            guard let entry = card.destination else { return "" }
            switch entry.kind {
            case .shortcut: return localize("运行快捷指令", "Run shortcut")
            case .website: return entry.url?.host ?? localize("网址", "Website")
            case .application: return localize("打开应用", "Open app")
            case .file: return localize("打开项目", "Open item")
            }
        default: return ""
        }
    }
}

struct WeatherToolDetail: View {
    @Environment(\.dualDockLanguage) private var language
    @ObservedObject var data: ToolDataService
    let cityName: String?
    let editCity: () -> Void

    var body: some View {
        ToolCardPanel {
            ToolCardHeading(language("天气", "Weather"), symbol: "cloud.sun", tint: .cyan) {
                if case .conditions(let reading, _) = data.weather {
                    Link(destination: reading.attributionURL) {
                        Image(systemName: "info.circle")
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel(language("天气数据来源：", "Weather data from ") + reading.attributionName)
                    .help(reading.attributionName)
                }
            }
            if case .conditions(let reading, let stale) = data.weather {
                let condition = reading.condition(in: language)
                HStack(spacing: 12) {
                    Image(systemName: condition.symbol)
                        .font(.system(size: 25, weight: .medium)).foregroundStyle(.cyan)
                        .accessibilityHidden(true)
                    Text(reading.degrees + "C").font(ToolCardStyle.value)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(reading.city.name).font(ToolCardStyle.title)
                        Text(condition.text).foregroundStyle(.secondary)
                    }
                }
                VStack(alignment: .leading, spacing: 3) {
                    if let forecast = reading.forecastAt {
                        Text(language("预报时段 ", "Forecast for ") + forecast.formatted(date: .abbreviated, time: .shortened))
                    }
                    Text((stale ? language("上次更新 ", "Last updated ") : language("更新于 ", "Updated ")) +
                         reading.fetchedAt.formatted(date: .abbreviated, time: .shortened))
                }.font(ToolCardStyle.caption).foregroundStyle(.secondary)
            } else {
                if let cityName { Text(cityName).font(ToolCardStyle.title) }
                switch data.weather {
                case .loading: Text(language("更新中…", "Updating…"))
                case .noCity: Text(language("尚未选择城市", "No city selected"))
                default: Text(language("天气暂不可用", "Weather unavailable"))
                }
            }
            HStack {
                Button(language("刷新", "Refresh"), action: data.refreshWeather)
                Button(language("更改城市…", "Change City…"), action: editCity)
            }.controlSize(.small)
        }
    }
}
