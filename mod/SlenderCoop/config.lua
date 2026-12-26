-- SlenderCoop settings. The file is read again every time you host or join.
-- Everything else (connection, number of players, voting, difficulty of the page chapters) is set in the Multiplayer menu.
return {
    wipe_delay_seconds = 4, -- pause between the last death and the restart
    loading_screen_seconds = 3, -- minimum loading screen time in co-op (the game itself uses 10)

    slender_retarget_seconds = 20, -- how often Slender Man reconsiders whom to hunt
    slender_isolation_weight = 1.0, -- 0 = always hunts the closest player, higher = prefers isolated players

    auto_snapshot = true, -- write a state dump to the log a few seconds after each level starts
}
