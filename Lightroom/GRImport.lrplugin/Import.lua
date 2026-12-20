local LrApplication = import "LrApplication"
local LrDialogs = import "LrDialogs"
local LrFileUtils = import "LrFileUtils"
local LrPathUtils = import "LrPathUtils"
local LrTasks = import "LrTasks"
local LrUUID = import "LrUUID"

local function shellQuote(value)
    return "'" .. value:gsub("'", "'\\''") .. "'"
end

LrTasks.startAsyncTask(function()
    local helper = LrPathUtils.child(_PLUGIN.path, "GRImport.app")
    if LrFileUtils.exists(helper) ~= "directory" then
        LrDialogs.message("GRImport helper is missing", "Build and install the complete GRImport plug-in bundle.", "critical")
        return
    end

    local result = LrPathUtils.child(LrPathUtils.getStandardFilePath("temp"), "grimport-" .. LrUUID.generateUUID())
    local command = "/usr/bin/open -W -n -a " .. shellQuote(helper) ..
        " --args --result-file " .. shellQuote(result)
    local status = LrTasks.execute(command)
    if status ~= 0 then
        LrDialogs.message("Could not open GRImport", "Check the helper application and try again.", "critical")
        return
    end
    -- Closing the helper without preparing a batch is a normal cancellation.
    if LrFileUtils.exists(result) ~= "file" then return end

    local path = LrFileUtils.readFile(result)
    LrFileUtils.delete(result)
    local root = LrPathUtils.child(LrPathUtils.getStandardFilePath("home"), "Library/Application Support/GRImport/Imports")
    root = LrPathUtils.standardizePath(root) .. "/"
    if type(path) ~= "string" or not LrPathUtils.isAbsolute(path) then
        LrDialogs.message("Invalid import folder", "Prepare the selected photos again.", "critical")
        return
    end
    path = LrPathUtils.standardizePath(path)
    if path:sub(1, #root) ~= root or LrFileUtils.exists(path) ~= "directory" then
        LrDialogs.message("Import folder unavailable", "Prepare the selected photos again.", "critical")
        return
    end
    LrApplication.activeCatalog():triggerImportUI(path)
end)
