import Foundation

enum EverydayCard: String, CaseIterable {
    case note, checklist, units, percent, split, dates, pace, counter, water, stopwatch, clock

    var names: (zh: String, en: String, symbol: String) {
        guard let definition = InstalledProject.catalog.first(where: { $0.key == rawValue }) else {
            return (rawValue,rawValue,"square")
        }
        return (definition.title,definition.title,definition.symbol)
    }

    @MainActor func surface(title: String, chinese: Bool, now: Date = Date()) throws -> TaskSurface {
        guard let entry = InstalledProject.catalog.first(where:{ $0.key == rawValue }) else { throw PipelineFailure.targetUnavailable }
        var value = try entry.make(at:now)
        value.title = title
        value.preset = rawValue
        return value
    }

}

extension AppModel {
    func openInstalledCopy(_ project:InstalledProject, request:String, id:UUID, content:String?, items:[String]?,
                           receivedAt:Date = Date()) async throws {
        var surface = try project.make(at:receivedAt)
        let base = project.title
        let names = Set(listedTasks.map(\.title))
        var index = 1
        while names.contains(surface.title) {
            index += 1
            surface.title = "\(index) \(base)"
        }
        var inputs = [String:Any]()
        inputs["message"] = content
        inputs["items"] = items
        if !inputs.isEmpty {
            guard let code = project.prepareInputs, Set(inputs.keys).isSubset(of:project.initialInputs ?? []) else {
                throw PipelineFailure.interpretation
            }
            let response = try await taskCode.run(code:code,input:inputs,state:surface.state,declaredInputs:Array(inputs.keys))
            let values = try TaskVerification.checkedActionOutput(response,at:"$.state")
            guard Set(values.keys).isSubset(of:surface.state.keys) else { throw PipelineFailure.interpretation }
            surface.state.merge(values) { _,new in new }
        }
        try Task.checkCancellation()
        guard InstalledProject.local(project.key,in:preferences)?.id == project.id else { throw PipelineFailure.targetUnavailable }
        try RequestRun.$current.withValue(RequestRun(model: self)) {
            try commitTaskSurface(surface, id: id, ticket: nil)
        }
        if let i = sideTasks.firstIndex(where: { $0.id == id }) {
            sideTasks[i].intent = request
            persistTaskShelf()
        }
        presentNewTask(id, request: request, nextUse: .choose)
        await floatingWindows.waitForInitialLayout(id)
    }
}
