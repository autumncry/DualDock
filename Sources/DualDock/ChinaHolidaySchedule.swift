import Foundation

/// Mainland China's published nationwide holiday periods and replacement workdays.
/// Coverage is explicit so an unpublished or unbundled year is never inferred.
enum ChinaHolidaySchedule {
    fileprivate enum Festival {
        case newYear, spring, qingming, labour, dragonBoat, midAutumn, national, nationalAndMidAutumn

        func name(in language: AppLanguage) -> String {
            switch self {
            case .newYear: return language("元旦", "New Year’s Day")
            case .spring: return language("春节", "Spring Festival")
            case .qingming: return language("清明节", "Qingming Festival")
            case .labour: return language("劳动节", "Labour Day")
            case .dragonBoat: return language("端午节", "Dragon Boat Festival")
            case .midAutumn: return language("中秋节", "Mid-Autumn Festival")
            case .national: return language("国庆节", "National Day")
            case .nationalAndMidAutumn: return language("国庆节、中秋节", "National Day and Mid-Autumn Festival")
            }
        }
    }

    struct Annotation {
        let isWorkday: Bool
        fileprivate let festival: Festival
        func name(in language: AppLanguage) -> String { festival.name(in: language) }
    }

    private struct Period {
        let days: ClosedRange<String>
        let workdays: [String]
        let festival: Festival

        init(_ festival: Festival, _ first: String, _ last: String, work: [String] = []) {
            self.festival = festival
            days = first...last
            workdays = work
        }
    }

    static func covers(_ year: Int) -> Bool { (2024...2027).contains(year) }

    /// dayKey is the selected Gregorian cell's yyyy-MM-dd, regardless of the current timezone.
    static func annotation(for dayKey: String) -> Annotation? {
        for period in periods {
            if period.days.contains(dayKey) { return Annotation(isWorkday: false, festival: period.festival) }
            if period.workdays.contains(dayKey) { return Annotation(isWorkday: true, festival: period.festival) }
        }
        return nil
    }

    private static let periods: [Period] = [
        // 国办发明电〔2023〕7号 https://jdjc.mof.gov.cn/fgzd/202310/t20231025_3913088.htm
        .init(.newYear, "2024-01-01", "2024-01-01"),
        .init(.spring, "2024-02-10", "2024-02-17", work: ["2024-02-04", "2024-02-18"]),
        .init(.qingming, "2024-04-04", "2024-04-06", work: ["2024-04-07"]),
        .init(.labour, "2024-05-01", "2024-05-05", work: ["2024-04-28", "2024-05-11"]),
        .init(.dragonBoat, "2024-06-08", "2024-06-10"),
        .init(.midAutumn, "2024-09-15", "2024-09-17", work: ["2024-09-14"]),
        .init(.national, "2024-10-01", "2024-10-07", work: ["2024-09-29", "2024-10-12"]),
        // 国办发明电〔2024〕12号 https://www.gov.cn/zhengce/content/202411/content_6986382.htm
        .init(.newYear, "2025-01-01", "2025-01-01"),
        .init(.spring, "2025-01-28", "2025-02-04", work: ["2025-01-26", "2025-02-08"]),
        .init(.qingming, "2025-04-04", "2025-04-06"),
        .init(.labour, "2025-05-01", "2025-05-05", work: ["2025-04-27"]),
        .init(.dragonBoat, "2025-05-31", "2025-06-02"),
        .init(.nationalAndMidAutumn, "2025-10-01", "2025-10-08", work: ["2025-09-28", "2025-10-11"]),
        // 国办发明电〔2025〕7号 https://www.gov.cn/zhengce/zhengceku/202511/content_7047091.htm
        .init(.newYear, "2026-01-01", "2026-01-03", work: ["2026-01-04"]),
        .init(.spring, "2026-02-15", "2026-02-23", work: ["2026-02-14", "2026-02-28"]),
        .init(.qingming, "2026-04-04", "2026-04-06"),
        .init(.labour, "2026-05-01", "2026-05-05", work: ["2026-05-09"]),
        .init(.dragonBoat, "2026-06-19", "2026-06-21"),
        .init(.midAutumn, "2026-09-25", "2026-09-27"),
        .init(.national, "2026-10-01", "2026-10-07", work: ["2026-09-20", "2026-10-10"]),
        // 国办发明电〔2026〕10号 https://www.shache.gov.cn/scx/c118335/202611/6dbd74b2ceba40f886c7decc9a81e527.shtml
        .init(.newYear, "2027-01-01", "2027-01-03"),
        .init(.spring, "2027-02-05", "2027-02-13", work: ["2027-01-31", "2027-02-14"]),
        .init(.qingming, "2027-04-03", "2027-04-05"),
        .init(.labour, "2027-05-01", "2027-05-05", work: ["2027-05-08"]),
        .init(.dragonBoat, "2027-06-09", "2027-06-09"),
        .init(.midAutumn, "2027-09-15", "2027-09-15"),
        .init(.national, "2027-10-01", "2027-10-07", work: ["2027-09-26", "2027-10-09"])
    ]
}
