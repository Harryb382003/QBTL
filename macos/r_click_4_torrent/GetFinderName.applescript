-- ==================================================
--  GetFinderName.applescript
--  Returns visible Finder name for a POSIX path
-- ==================================================

on run argv
    if (count of argv) is not 1 then return "Error: Expected one argument."
    set thePath to item 1 of argv
    tell application "Finder"
        set theItem to (POSIX file thePath) as alias
        set itemName to name of theItem
    end tell
    return itemName
end run
