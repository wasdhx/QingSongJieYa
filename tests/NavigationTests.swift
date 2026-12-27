import Foundation
@testable import Jieya

let root = URL(filePath:CommandLine.arguments[1],directoryHint:.isDirectory)
let folder = root.child("folder")
try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
let source = folder.child("example.zip")
let marker = Data("original".utf8)
try marker.write(to:source,options:.withoutOverwriting)
let workspace = Workspace()
workspace.add([folder])
precondition(workspace.hasFolder && workspace.page == .queue)
workspace.batchPassword = "temporary"
workspace.notice = "没有找到可解压的文件。"
workspace.back()
precondition(workspace.page == .home && workspace.inputs.isEmpty)
precondition(workspace.batchPassword.isEmpty && workspace.notice == nil && !workspace.hasFolder)

workspace.add([folder])
workspace.batchPassword = "session"
let item = BatchItem(group:Volumes.plain(source))
workspace.review = [item]
let inventory = try Inventory("Type = zip\n----------\nPath = file.txt\nSize = 1\n")
workspace.archive = try ArchivePreview(item:item,inventory:inventory,check:{})
precondition(workspace.page == .archive)
workspace.back()
precondition(workspace.page == .review && workspace.review?.first?.id == item.id)
workspace.back()
precondition(workspace.page == .queue && workspace.hasFolder && workspace.batchPassword == "session")
workspace.running = true
workspace.back()
precondition(workspace.page == .busy && !workspace.cancelling && workspace.inputs.count == 1)
workspace.running = false
workspace.showSettings = true
workspace.back()
precondition(workspace.page == .queue && workspace.inputs.count == 1)
workspace.showSettings = false
workspace.back()
precondition(workspace.page == .home && workspace.batchPassword.isEmpty)
workspace.add([source])
workspace.reports = [Report(source:source,output:nil,message:"test")]
precondition(workspace.page == .results)
workspace.back()
precondition(workspace.reports.isEmpty && workspace.page == .home)
let unchanged = try Data(contentsOf:source)
precondition(unchanged == marker)
print("Navigation: folder, archive, review, busy, sheet, results and source preservation passed")
