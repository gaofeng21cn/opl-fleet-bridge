import Foundation

enum SidebarDestination: String, CaseIterable, Identifiable {
    case gateway
    case agents
    case codexOverview
    case codexAllModels
    case codexCustomModels
    case gatewayLogs
    case codexSyncLogs

    var id: String { rawValue }

    var title: String {
        switch self {
        case .gateway: return "OPL Gateway"
        case .agents: return "Agent 配置分发"
        case .codexOverview: return "目录概览"
        case .codexAllModels: return "全部模型"
        case .codexCustomModels: return "自定义模型"
        case .gatewayLogs: return "网关与分发日志"
        case .codexSyncLogs: return "目录同步日志"
        }
    }

    var icon: String {
        switch self {
        case .gateway: return "network"
        case .agents: return "bolt.horizontal.circle"
        case .codexOverview: return "rectangle.3.group"
        case .codexAllModels: return "square.stack.3d.up"
        case .codexCustomModels: return "slider.horizontal.3"
        case .gatewayLogs: return "doc.text.below.ecg"
        case .codexSyncLogs: return "clock.arrow.circlepath"
        }
    }

    static let controlPlaneItems: [SidebarDestination] = [.gateway, .agents]
    static let codexCatalogItems: [SidebarDestination] = [.codexOverview, .codexAllModels, .codexCustomModels]
    static let diagnosticItems: [SidebarDestination] = [.gatewayLogs, .codexSyncLogs]

    static func resolve(_ rawValue: String) -> SidebarDestination {
        if let exact = SidebarDestination(rawValue: rawValue) {
            return exact
        }
        switch rawValue {
        case "overview":
            return .codexOverview
        case "allModels", "codexCatalog":
            return .codexAllModels
        case "customModels":
            return .codexCustomModels
        case "logs":
            return .codexSyncLogs
        case "logsAndSettings":
            return .gatewayLogs
        default:
            return .gateway
        }
    }
}
