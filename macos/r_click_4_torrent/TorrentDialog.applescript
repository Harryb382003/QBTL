on run argv
    if (count of argv) < 2 then return ""
    set visibleName to item 1 of argv
    set listFile to item 2 of argv

    -- Read null-delimited list safely
    set rawList to do shell script "cat " & quoted form of listFile
    set AppleScript's text item delimiters to ASCII character 0
    set torrentList to every text item of rawList
    set AppleScript's text item delimiters to ""

    -- Clean blanks
    set cleanedList to {}
    repeat with L in torrentList
        set thisLine to (L as string)
        if thisLine is not "" then set end of cleanedList to thisLine
    end repeat

    if (count of cleanedList) = 0 then
        display dialog "No torrent entries available." buttons {"OK"}
        return ""
    end if

    tell application "System Events"
        activate
        set chosenItem to choose from list cleanedList ¬
            with title "Find Torrent" ¬
            with prompt ("Multiple torrents found for “" & ¬
            visibleName & "”:") ¬
            OK button name "Open" cancel button name "Cancel"
        if chosenItem is false then return ""
        return item 1 of chosenItem
    end tell
end run
