-- | Shell fragments for an anchor: the shell that leads the process group of a
-- subprocess, and stays unreaped until its parent has cleaned the group up.
-- "Akyuu.Embed" and "Akyuu.Sync.Process" build their scripts from them.
module Akyuu.Anchor
  ( closeInherited,
    whileParentLives,
    killOwnGroup,
  )
where

-- | Close every descriptor above 2, so that the command does not inherit a
-- store lock or a temporary file.
--
-- The shell lists its open descriptors. @process.close_fds@ scans the full
-- descriptor limit, which can cost seconds for each call on Darwin. Some
-- shells (dash) cannot name a descriptor above 9 in a redirection: there
-- @exec 10>&-@ runs a program named 10 and ends the shell. A subshell probe
-- finds this, and such a shell closes only 3 to 9.
closeInherited :: String
closeInherited =
  "if [ -d /dev/fd ]; then "
    <> "if (eval 'exec 10>&-') 2>/dev/null; then wide=1; else wide=; fi; "
    <> "for path in /dev/fd/*; do fd=${path##*/}; case $fd in ''|*[!0-9]*|0|1|2) continue;; esac; case $wide:$fd in :??*) continue;; esac; eval \"exec $fd>&-\" 2>/dev/null || true; done; "
    <> "fi; "

-- | Wait until the parent kills this shell, or until the parent is gone. An
-- akyuu that is killed cannot clean up, so the shell must end by itself. It
-- looks once a second. @$PPID@ keeps the id of the first parent.
whileParentLives :: String
whileParentLives = "while kill -0 \"$PPID\" 2>/dev/null; do sleep 1; done; "

-- | Kill the process group that this shell leads, and this shell with it. If
-- the shell does not lead a group, this does nothing. Do not write @kill 0@
-- here: that is the group which the shell is in, and in the rare case that the
-- new group was not made, it is the group of whoever started akyuu. Do not
-- write @kill -KILL --@ either: dash takes the @--@ for a process id.
killOwnGroup :: String
killOwnGroup = "kill -s KILL -- -$$ 2>/dev/null; "
