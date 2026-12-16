import Foundation

extension AgentController {
    func progressLabel(_ tool: String) -> String {
        switch tool {
        case "call_tool","read_tool_resource": model.userText("正在连接服务…", "Contacting service…")
        case "load_tools", "discover_tools": model.userText("正在准备工具…", "Preparing task tools…")
        case "run_python", "run_command": model.userText("正在运行程序…", "Running the program…")
        case "publish_files": model.userText("正在核对文件…", "Checking the files…")
        case "workspace_files": model.userText("正在处理文件…", "Working with files…")
        case "develop": model.userText("正在测试程序…", "Testing the program…")
        case "preview_card": model.userText("正在预览卡片…", "Previewing the card…")
        case "run_code": model.userText("正在核算结果…", "Checking the calculation…")
        case "repair_step": model.userText("正在修正…", "Preparing a correction…")
        case "present_results", "present_ui", "compose_ui", "manage_task", "build_data_tool": model.userText("正在检查卡片…", "Building and checking the card…")
        case "device_capabilities", "read_public", "search_public", "read_value", "query_api", "inspect_api": model.userText("正在读取数据…", "Reading the data source…")
        case "observe", "navigate", "screenshot": model.userText("正在检查来源…", "Checking the source page…")
        case "control_task", "act", "control_media": model.userText("正在执行操作…", "Applying the task action…")
        case "finish": model.userText("正在核对结果…", "Verifying the result…")
        case "reuse_ui", "reuse_saved_ui": model.userText("正在载入布局…", "Binding the saved layout…")
        case "calendar_create","calendar_events": model.userText("正在核对日历…", "Checking the calendar…")
        case "find_music": model.userText("正在查找音频…", "Finding playback…")
        case "timer_start": model.userText("正在启动计时…", "Starting the countdown…")
        default: model.userText("正在更新任务…", "Updating the task…")
        }
    }
}
