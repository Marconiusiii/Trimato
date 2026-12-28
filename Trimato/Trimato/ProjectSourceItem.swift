import Foundation

nonisolated enum ProjectSourceItemID: Hashable, Sendable {
    case project(UUID)
    case timeline(UUID)
    case clips(UUID)
    case generators(UUID)
    case folder(UUID)
    case asset(UUID)
}

nonisolated struct ProjectSourceItem: Identifiable, Equatable, Sendable {
    let id: ProjectSourceItemID
    let name: String
    let children: [ProjectSourceItem]

    var isExpandable: Bool {
        switch id {
        case .project, .clips, .generators, .folder: true
        case .timeline, .asset: false
        }
    }

    static func hierarchy(for project: TrimatoProject) -> ProjectSourceItem {
        let filedIDs = Set(project.folders.flatMap(\.assetIDs))
        let unfiled = importedAssets(in: project)
            .filter { !filedIDs.contains($0.id) }
            .map { ProjectSourceItem(id: .asset($0.id), name: $0.name, children: []) }
		let captions = project.captionSources.map { ProjectSourceItem(id: .asset($0.id), name: $0.name, children: []) }
        let folders = project.folders.map { folder in
            ProjectSourceItem(
                id: .folder(folder.id),
                name: folder.name,
                children: folder.assetIDs.compactMap { id in
                    project.asset(id: id).flatMap { $0.generator == nil ? $0 : nil }.map {
                        ProjectSourceItem(id: .asset($0.id), name: $0.name, children: [])
                    }
                }
            )
        }
        let generators = project.media.filter { $0.generator != nil }
        let generatedItems = generators.isEmpty ? [] : [ProjectSourceItem(
            id: .generators(project.id), name: "Generators",
            children: generators.map { ProjectSourceItem(id: .asset($0.id), name: $0.name, children: []) }
        )]
        return ProjectSourceItem(
            id: .project(project.id),
            name: project.name,
            children: [
                ProjectSourceItem(id: .timeline(project.id), name: "Project Timeline", children: []),
				ProjectSourceItem(id: .clips(project.id), name: "Clips", children: unfiled + captions),
            ] + folders + generatedItems
        )
    }

    static func importedAssets(in project: TrimatoProject) -> [MediaAssetRecord] {
        project.media.filter { $0.generator == nil }
    }

    static func deletionFocus(afterDeleting assetID: UUID, in project: TrimatoProject) -> ProjectSourceItemID {
        let generated = project.asset(id: assetID)?.generator != nil
        let peers = project.media.filter { ($0.generator != nil) == generated }
        return ProjectSourceDeletionFocus.target(afterDeleting: assetID, from: peers, projectID: project.id)
    }

    func item(withID requestedID: ProjectSourceItemID) -> ProjectSourceItem? {
        if id == requestedID { return self }
        for child in children {
            if let match = child.item(withID: requestedID) { return match }
        }
        return nil
    }

    var defaultExpandedIDs: Set<ProjectSourceItemID> {
        var result: Set<ProjectSourceItemID> = []
        collectDefaultExpandedIDs(into: &result)
        return result
    }

    func ancestorIDs(of requestedID: ProjectSourceItemID) -> [ProjectSourceItemID] {
        if id == requestedID { return [] }
        for child in children {
            if child.id == requestedID { return [id] }
            let childAncestors = child.ancestorIDs(of: requestedID)
            if !childAncestors.isEmpty {
                return [id] + childAncestors
            }
        }
        return []
    }

    private func collectDefaultExpandedIDs(into result: inout Set<ProjectSourceItemID>) {
        if isExpandable { result.insert(id) }
        for child in children {
            child.collectDefaultExpandedIDs(into: &result)
        }
    }

    static func sourceID(for selection: EditorSelection, projectID: UUID) -> ProjectSourceItemID {
        switch selection {
        case .asset(let id): .asset(id)
        case .project, .timelineClip, .cutaway, .transition, .track: .timeline(projectID)
        }
    }
}
