{-# LANGUAGE OverloadedStrings #-}

module SyncProcessTests (syncProcessTests) where

import Akyuu.Anchor (killOwnGroup, whileParentLives)
import Akyuu.Sync.Process (ProcessError (GitFailed, GitOutputLimit, GitProcessIO, GitStorageLimit, GitTimeout), deadline, runGit)
import Control.Concurrent (forkIO, killThread, newEmptyMVar, putMVar, takeMVar, threadDelay)
import Control.Exception (finally)
import Control.Monad (void)
import Data.ByteString.Char8 qualified as BC
import Support (assertKilled, withTempDir)
import System.Directory (createDirectory, doesFileExist, findExecutable)
import System.Environment (getEnv, getEnvironment, getExecutablePath, lookupEnv)
import System.Exit (ExitCode (ExitFailure, ExitSuccess))
import System.FileLock (SharedExclusive (Exclusive), lockFile, unlockFile, withTryFileLock)
import System.FilePath ((</>))
import System.Posix.Files (setFileMode)
import System.Process (CreateProcess (close_fds, create_group, env), proc, readCreateProcessWithExitCode, readProcess)
import System.Timeout (timeout)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase, (@?=))

-- Environment changes stay in a child process, isolated from parallel tests.
isolated :: String -> BC.ByteString -> (FilePath -> IO ()) -> IO ()
isolated name script action = do
  worker <- lookupEnv "AKYUU_SYNC_WORKER_ROOT"
  case worker of
    Just root -> action root
    Nothing -> withTempDir $ \root -> do
      let bin = root </> "bin"
      createDirectory bin
      shell <- findExecutable "sh" >>= maybe (ioError (userError "The subprocess tests require sh on PATH.")) pure
      BC.writeFile (bin </> "git") (BC.pack ("#!" <> shell <> "\n") <> script <> "\n")
      setFileMode (bin </> "git") 0o700
      executable <- getExecutablePath
      inherited <- getEnvironment
      path <- getEnv "PATH"
      let environment = [("PATH", bin <> ":" <> path), ("AKYUU_SYNC_WORKER_ROOT", root), ("AKYUU_TEST_MARKER", root </> "survived"), ("AKYUU_TEST_STARTED", root </> "started"), ("AKYUU_TEST_CHILD", root </> "child"), ("AKYUU_TEST_DISK", root)] <> filter (\(key, _) -> key `notElem` ["PATH", "AKYUU_SYNC_WORKER_ROOT", "AKYUU_TEST_MARKER", "AKYUU_TEST_STARTED", "AKYUU_TEST_CHILD", "AKYUU_TEST_DISK"]) inherited
          command = (proc executable ["-p", "$0 ~ /" <> name <> "/", "--num-threads=1"]) {env = Just environment, close_fds = True}
      result <- timeout 15000000 (readCreateProcessWithExitCode command "")
      case result of
        Just (ExitSuccess, _, _) -> pure ()
        Just (_, out, err) -> assertFailure (out <> err)
        Nothing -> assertFailure "The isolated process test exceeded its deadline."

started :: FilePath -> IO ()
started root = do
  result <- timeout 3000000 loop
  result @?= Just ()
  where
    loop = do found <- doesFileExist (root </> "started"); if found then pure () else threadDelay 10000 >> loop

syncProcessTests :: TestTree
syncProcessTests =
  testGroup
    "bounded sync subprocesses"
    [ scenario "a failed command keeps its last diagnostic lines" "echo first >&2; echo second >&2; echo third >&2; printf 'fatal: no\\tremote\\n' >&2; exit 3" $ \_ -> do
        end <- deadline 5
        runGit end Nothing ["--version"] "" 64 >>= (@?= Left (GitFailed 3 "second; third; fatal: no remote")),
      scenario "a dead wrapper shell fails before the deadline" "kill -KILL $PPID" $ \_ -> do
        end <- deadline 10
        result <- timeout 4000000 (runGit end Nothing ["--version"] "" 64)
        result @?= Just (Left GitProcessIO),
      scenario "stdout is bounded" "printf '%01000d' 0" $ \_ -> do
        end <- deadline 5
        runGit end Nothing ["--version"] "" 64 >>= (@?= Left GitOutputLimit),
      scenario "private Git storage is bounded during the command" "truncate -s 600M \"$AKYUU_TEST_DISK/large\"; sleep 30" $ \root -> do
        end <- deadline 5
        runGit end (Just root) ["--version"] "" 64 >>= (@?= Left GitStorageLimit),
      scenario "timeout kills a TERM-resistant child" "(trap '' TERM; sleep 2; printf alive > \"$AKYUU_TEST_MARKER\"; sleep 30) & printf %s \"$!\" > \"$AKYUU_TEST_CHILD\"; while :; do sleep 1; done" $ \root -> do
        end <- deadline 1
        runGit end Nothing ["--version"] "" 64 >>= (@?= Left GitTimeout)
        assertKilled 1300000 (root </> "child") (root </> "survived"),
      scenario "an exited Git process cannot leave a live descendant" "(trap '' TERM; sleep 2; printf alive > \"$AKYUU_TEST_MARKER\"; sleep 30) & printf %s \"$!\" > \"$AKYUU_TEST_CHILD\"; exit 0" $ \root -> do
        end <- deadline 5
        runGit end Nothing ["--version"] "" 64 >>= (@?= Right "")
        assertKilled 2100000 (root </> "child") (root </> "survived"),
      scenario "cancellation cleans the owned process group" "(trap '' TERM; sleep 2; printf alive > \"$AKYUU_TEST_MARKER\"; sleep 30) & printf %s \"$!\" > \"$AKYUU_TEST_CHILD\"; printf yes > \"$AKYUU_TEST_STARTED\"; while :; do sleep 1; done" $ \root -> do
        end <- deadline 30
        done <- newEmptyMVar
        worker <- forkIO (void (runGit end Nothing ["--version"] "" 64) `finally` putMVar done ())
        started root
        killThread worker
        timeout 3000000 (takeMVar done) >>= (@?= Just ())
        assertKilled 2100000 (root </> "child") (root </> "survived"),
      scenario "a Git child does not retain its parent's file lock" "printf yes > \"$AKYUU_TEST_STARTED\"; until [ -e \"$AKYUU_TEST_DISK/release\" ]; do sleep 0.05; done" $ \root -> do
        -- The child runs until the test has tried the lock.
        held <- lockFile (root </> "probe.lock") Exclusive
        done <- newEmptyMVar
        end <- deadline 5
        _ <- forkIO (runGit end Nothing ["--version"] "" 64 >>= putMVar done)
        started root
        unlockFile held
        available <- withTryFileLock (root </> "probe.lock") Exclusive (const (pure True))
        available @?= Just True
        BC.writeFile (root </> "release") ""
        result <- timeout 6000000 (takeMVar done)
        result @?= Just (Right ""),
      testCase "an anchor waits for its parent, and ends when the parent is gone" $ withTempDir $ \root -> do
        -- The outer shell is the parent. It leaves the anchor behind when the
        -- anchor has looked for it three times. A short 'sleep' of the test
        -- replaces the one of the anchor, and counts.
        let anchor = "n=0; sleep() { n=$((n+1)); if [ $n -eq 3 ]; then : > \"$root/looked\"; fi; command sleep 0.05; }; root=$0; " <> whileParentLives <> ": > \"$root/ended\""
            script = "sh -c \"$1\" \"$0\" >/dev/null & until [ -e \"$0/looked\" ] || [ -e \"$0/ended\" ]; do sleep 0.02; done; [ -e \"$0/ended\" ] && echo early; exit 0"
            ended = doesFileExist (root </> "ended") >>= \there -> if there then pure () else threadDelay 20000 >> ended
        timeout 10000000 (readProcess "sh" ["-c", script, root, anchor] "") >>= (@?= Just "")
        timeout 5000000 ended >>= (@?= Just ()),
      testCase "an anchor kills only a group that it leads" $ do
        -- The inner shell is in the group of the outer one, which must live.
        readProcess "sh" ["-c", "sh -c \"$1\"; echo alive", "sh", killOwnGroup] "" >>= (@?= "alive\n")
        (code, out, _) <- readCreateProcessWithExitCode (proc "sh" ["-c", "sleep 30 & " <> killOwnGroup <> "echo alive"]) {create_group = True} ""
        (code, out) @?= (ExitFailure (-9), "")
    ]
  where
    scenario name script action = testCase name (isolated name script action)
