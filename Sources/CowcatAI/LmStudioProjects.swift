import Foundation

/// A project that already exists in LM Studio LmStudio on this machine.
struct LmStudioProject: Identifiable, Hashable {
    let id: String
    let name: String
    let workingDirectory: URL
}

/// Reads LmStudio's own project registry so cowcat.ai can open the same
/// workspaces (LmStudio stores them in ~/.lmstudio/apps/lmstudio).
enum LmStudioProjects {
    static func discover() -> [LmStudioProject] {
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".lmstudio/apps/lmstudio", isDirectory: true)
        let registry = base.appendingPathComponent(".internal/projects-registry.json")
        guard let data = try? Data(contentsOf: registry),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let json = root["json"] as? [String: Any],
              let projects = json["projects"] as? [[Any]] else { return [] }

        var result: [LmStudioProject] = []
        for entry in projects {
            guard entry.count == 2,
                  let pid = entry[0] as? String,
                  let info = entry[1] as? [String: Any],
                  let wd = info["projectWorkingDirectoryPath"] as? String,
                  !wd.isEmpty else { continue }
            let directory = URL(fileURLWithPath: wd)
            guard FileManager.default.fileExists(atPath: directory.path) else { continue }

            var name = pid == "default-project-identifier" ? "Default project" : pid
            let projectJSON = base.appendingPathComponent("projects/\(pid)/project.json")
            if let pdata = try? Data(contentsOf: projectJSON),
               let obj = try? JSONSerialization.jsonObject(with: pdata) as? [String: Any],
               let projectName = obj["name"] as? String, !projectName.isEmpty {
                name = projectName
            }
            result.append(LmStudioProject(id: pid, name: name,
                                        workingDirectory: directory.standardizedFileURL))
        }
        return result.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }
}
