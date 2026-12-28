{-# LANGUAGE OverloadedStrings #-}

module EmbedTests (embedTests) where

import Akyuu.Config (Config (cfgEmbed), EmbedSettings (esCommand, esCommandEnv, esKey, esQueryPrefix), loadConfigWithEnv)
import Akyuu.Embed (Embedder (Embedder, embArgs, embDocumentPrefix, embMaxChars, embQueryPrefix, embTimeout), Role (Document, QueryText), Vector, chunkText, closeVectors, cosine, decodeVector, encodeVector, fingerprint, fuse, loadVectors, openVectors, parseVector, pruneVectors, putVectors, putVectorsWithFingerprint, rankBySimilarity, recordFingerprint, runEmbedder, storedFingerprint)
import Akyuu.Embed qualified
import Akyuu.EmbedQueue (offer, settleSmall, withEmbedQueue, withEmbedQueueOptions)
import Akyuu.Fs (ignoreIO)
import Akyuu.Ops (EmbedReport (embedChanged, embedded), Embedding (Queued), Env (envConfig, envEmbedding), SearchMode (MeaningOnly, TextOnly), addMemory, addUnderRef, embedMissing, relatedTopics, searchMemoriesMode)
import Akyuu.Query (Match (matchId), SearchResult (corrections, matches), defaultSearchOptions)
import Akyuu.Refs (mkName, nameText)
import Akyuu.Related (Reason (SimilarText), Related (relName, relReason), defaultConfig)
import Akyuu.SearchEval (Case (Case, caseCategory, caseExpect, caseGuess, caseQuery), parseCases, passes)
import Akyuu.Web.Read (readSearch)
import Control.Concurrent (forkFinally, killThread, threadDelay)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Exception (AsyncException (ThreadKilled), ErrorCall (ErrorCall), bracket, bracket_, finally, fromException, throwIO, try)
import Control.Monad (forM_, unless)
import Data.Aeson (toJSON)
import Data.ByteString qualified as BS
import Data.Either (isLeft)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (diffUTCTime, getCurrentTime)
import Data.Vector.Unboxed qualified as V
import Database.SQLite.Simple (execute_, withConnection)
import OpsTests (note, withOpsEnv)
import Support (at, nid, right, withTempDir)
import System.Directory (doesFileExist)
import System.Environment (getEnvironment)
import System.FilePath ((</>))
import System.IO (hClose)
import System.Posix.IO (createPipe, fdToHandle)
import System.Timeout (timeout)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertBool, assertFailure, testCase, (@?=))

embedTests :: TestTree
embedTests =
  testGroup
    "Akyuu.Embed"
    [ pureCases,
      evalSetCases,
      commandCases,
      optionalCases,
      queueCases,
      tableCases,
      chunkCases,
      searchCases
    ]

pureCases :: TestTree
pureCases =
  testGroup
    "vectors"
    [ testCase "cosine of the same direction is 1, of a right angle 0, of nothing 0" $ do
        abs (cosine (vec [1, 2, 3]) (vec [2, 4, 6]) - 1) < 1e-9 @?= True
        cosine (vec [1, 0]) (vec [0, 1]) @?= 0
        cosine (vec [0, 0]) (vec [1, 1]) @?= 0
        cosine (vec [1, 0]) (vec [1, 0, 0]) @?= 0,
      testCase "a vector survives encode and decode" $
        decodeVector (encodeVector (vec [0.5, -1.25, 3, 1e-3])) @?= Just (vec [0.5, -1.25, 3, 1e-3]),
      testCase "bytes of the wrong length are no vector" $
        decodeVector "abc" @?= Nothing,
      testCase "four output shapes are read" $ do
        parseVector "[1, 2.5]" @?= Right (vec [1, 2.5])
        parseVector "{\"embedding\": [1, 2]}" @?= Right (vec [1, 2])
        parseVector "{\"embeddings\": [[3, 4]]}" @?= Right (vec [3, 4])
        parseVector "{\"data\": [{\"embedding\": [5, 6], \"index\": 0}], \"model\": \"m\"}" @?= Right (vec [5, 6]),
      testCase "output that is not a vector is an error" $ do
        assertBool "not json" (isLeft (parseVector "hello"))
        assertBool "empty" (isLeft (parseVector "[]"))
        assertBool "words" (isLeft (parseVector "[\"a\"]"))
        assertBool "object" (isLeft (parseVector "{\"x\": 1}")),
      testCase "similarity ranks the nearest first and leaves out other lengths" $
        map fst (rankBySimilarity (vec [1, 0]) [(nid 1, vec [0, 1]), (nid 2, vec [1, 0.1]), (nid 3, vec [1, 0, 0])]) @?= [nid 2, nid 1],
      testCase "fusion puts what both lists have first" $
        fuse [[nid 1, nid 2, nid 3], [nid 3, nid 4, nid 1]] @?= [nid 1, nid 3, nid 2, nid 4]
    ]

evalSetCases :: TestTree
evalSetCases =
  testGroup
    "search set"
    [ testCase "lines are read, notes and guesses are marked" $ do
        let cs = parseCases "Some notes.\nexact | a b => x/y\nparaphrase | c d => p/q r/s (?)\nnone | e =>\nnot a case\n"
        map caseCategory cs @?= ["exact", "paraphrase", "none"]
        map caseExpect cs @?= [["x/y"], ["p/q", "r/s"], []]
        map caseGuess cs @?= [False, True, False]
        map caseQuery cs @?= ["a b", "c d", "e"],
      testCase "a case passes when an expected ref is found, or when none is expected and nothing is found" $ do
        let c = Case "exact" "q" ["x", "y"] False
            n = Case "none" "q" [] False
        passes c ["z", "y"] @?= True
        passes c ["z"] @?= False
        passes n [] @?= True
        passes n ["z"] @?= False
    ]

-- An embedder for a shell command, with the environment of the tests (the
-- command needs PATH).
fake :: Text -> IO Embedder
fake c = (\env -> Embedder c "fake" 5 4000 "" "" Nothing [] env "test") <$> getEnvironment

-- Run a fake command.
runFake :: Text -> Role -> Text -> IO (Either Text Vector)
runFake c role t = fake c >>= \e -> runEmbedder e role t

vec :: [Float] -> Vector
vec = V.fromList

commandCases :: TestTree
commandCases =
  testGroup
    "the command"
    [ testCase "the text goes in on stdin, the role goes in the environment" $ do
        r <- runFake "if [ \"$AKYUU_EMBED_ROLE\" = query ]; then echo '[9]'; else printf '[%s]' $(wc -c); fi" Document "abcd"
        r @?= Right (vec [4])
        q <- runFake "if [ \"$AKYUU_EMBED_ROLE\" = query ]; then echo '[9]'; fi" QueryText "x"
        q @?= Right (vec [9]),
      testCase "akyuu puts the prefix of the role before the text" $ do
        e <- (\x -> x {embQueryPrefix = "q: ", embDocumentPrefix = "document: "}) <$> fake "printf '[%s]' $(wc -c)"
        d <- runEmbedder e Document "abcd"
        d @?= Right (vec [14])
        q <- runEmbedder e QueryText "abcd"
        q @?= Right (vec [7]),
      testCase "a failing command is a Left, not an exception" $ do
        r <- runFake "exit 3" Document "x"
        assertBool "left" (isLeft r)
        r2 <- runFake "no-such-command-akyuu" Document "x"
        assertBool "left" (isLeft r2),
      testCase "a timeout stops the children of the command too" $ do
        t0 <- getCurrentTime
        e <- (\x -> x {embTimeout = 1}) <$> fake "sleep 20 | cat; echo '[1]'"
        r <- runEmbedder e Document "x"
        t1 <- getCurrentTime
        assertBool "timeout" (isLeft r)
        assertBool "returns soon, not when the child ends" (diffUTCTime t1 t0 < 10),
      testCase "a command that takes too long is a Left" $ do
        e <- (\x -> x {embTimeout = 1}) <$> fake "sleep 5; echo '[1]'"
        r <- runEmbedder e Document "x"
        assertBool "timeout" (isLeft r),
      testCase "an outer timeout cancels a command even after its stdout closes" $ do
        e <- (\x -> x {embTimeout = 10}) <$> fake "exec 1>&-; sleep 2"
        r <- timeout 100000 (runEmbedder e Document "x")
        r @?= Nothing,
      testCase "a successful command can leave a persistent model process running" $
        withTempDir $ \dir -> do
          let pid = dir </> "pid"
              alive = dir </> "alive"
              command =
                "(sleep 0.2; printf alive > "
                  <> shellQuote alive
                  <> "; exec sleep 20) </dev/null >/dev/null 2>&1 & printf '%s' \"$!\" > "
                  <> shellQuote pid
                  <> "; echo '[1]'"
              cleanup = do
                _ <- runFake ("kill -KILL $(cat " <> shellQuote pid <> ") 2>/dev/null; echo '[1]'") Document ""
                pure ()
          e <- fake command
          bracket_ (pure ()) cleanup $ do
            runEmbedder e Document "x" >>= (@?= Right (vec [1]))
            awaitFile alive
            readFile alive >>= (@?= "alive"),
      testCase "a failed command still stops its detached-stdio background children" $
        withTempDir $ \dir -> do
          let survived = dir </> "survived"
              command =
                "(sleep 1; printf survived > "
                  <> shellQuote survived
                  <> ") </dev/null >/dev/null 2>&1 & exit 3"
          e <- fake command
          r <- runEmbedder e Document "x"
          assertBool "the command failed" (isLeft r)
          threadDelay 1200000
          doesFileExist survived >>= (@?= False),
      testCase "invalid vector output also stops detached-stdio background children" $
        withTempDir $ \dir -> do
          let survived = dir </> "survived"
              command =
                "(sleep 1; printf survived > "
                  <> shellQuote survived
                  <> ") </dev/null >/dev/null 2>&1 & echo not-a-vector"
          e <- fake command
          r <- runEmbedder e Document "x"
          assertBool "invalid output failed" (isLeft r)
          threadDelay 1200000
          doesFileExist survived >>= (@?= False),
      testCase "cancellation kills children that ignore TERM and propagates to the caller" $
        withTempDir $ \dir -> do
          let ready = dir </> "ready"
              survived = dir </> "survived"
              command =
                "trap '' TERM; (sleep 1; printf survived > "
                  <> shellQuote survived
                  <> ") & printf ready > "
                  <> shellQuote ready
                  <> "; wait"
          e <- (\x -> x {embTimeout = 10}) <$> fake command
          done <- newEmptyMVar
          bracket (forkFinally (runEmbedder e Document "x") (putMVar done)) killThread $ \tid -> do
            awaitFile ready
            t0 <- getCurrentTime
            killThread tid
            result <- timeout 1000000 (takeMVar done)
            t1 <- getCurrentTime
            case result of
              Just (Left ex) -> fromException ex @?= Just ThreadKilled
              _ -> assertFailure ("cancellation did not propagate: " ++ show result)
            assertBool "cleanup is bounded" (diffUTCTime t1 t0 < 1)
          threadDelay 1200000
          doesFileExist survived >>= (@?= False),
      testCase "a detached child does not inherit non-CLOEXEC descriptors from the parent" $
        withTempDir $ \dir -> do
          let pid = dir </> "pid"
              ready = dir </> "ready"
              command =
                "(printf ready > "
                  <> shellQuote ready
                  <> "; exec sleep 20) </dev/null >/dev/null 2>&1 & printf '%s' \"$!\" > "
                  <> shellQuote pid
                  <> "; echo '[1]'"
              cleanup = do
                _ <- runFake ("kill -KILL $(cat " <> shellQuote pid <> ") 2>/dev/null; echo '[1]'") Document ""
                pure ()
          e <- fake command
          (rFd, wFd) <- createPipe
          rHandle <- fdToHandle rFd
          -- A handle, because it is closed twice. Another test can own the
          -- number of a closed descriptor.
          wHandle <- fdToHandle wFd
          flip finally (ignoreIO (hClose rHandle) >> ignoreIO (hClose wHandle)) $
            bracket_ (pure ()) cleanup $ do
              r <- runEmbedder e Document "x"
              r @?= Right (vec [1])
              awaitFile ready
              -- Close parent's write end. If the detached child inherited it,
              -- reading rHandle would block instead of seeing EOF immediately.
              hClose wHandle
              got <- timeout 1000000 (BS.hGetSome rHandle 16)
              got @?= Just BS.empty,
      testCase "the fingerprint leaves out the hashes of Nix store paths" $ do
        a <- fake "/nix/store/0123456789abcdfghijklmnpqrsvwxyz-akyuu-embed-llama/bin/akyuu-embed-llama"
        b <- fake "/nix/store/zyxwvsrqpnmlkjihgfdcba9876543210-akyuu-embed-llama/bin/akyuu-embed-llama"
        fingerprint a @?= fingerprint b,
      testCase "the fingerprint changes with a prefix or an argument" $ do
        a <- fake "akyuu-embed-llama"
        fingerprint a == fingerprint a {embQueryPrefix = "search_query: "} @?= False
        fingerprint a == fingerprint a {embArgs = [("gguf", "/models/b.gguf")]} @?= False
        fingerprint a {embArgs = [("a", "1"), ("b", "2")]} @?= fingerprint a {embArgs = [("b", "2"), ("a", "1")]}
    ]

tableCases :: TestTree
tableCases =
  testGroup
    "the table"
    [ testCase "a vector is kept for its model only" $
        withOpsEnv $ \dir _ -> do
          vs <- right =<< openVectors (dir </> "embeddings.sqlite")
          putVectors vs "m1" (nid 1) [vec [1, 2]]
          putVectors vs "m2" (nid 1) [vec [3]]
          putVectors vs "m1" (nid 1) [vec [5, 6], vec [7, 8]]
          loadVectors vs "m1" >>= (@?= [(nid 1, vec [5, 6]), (nid 1, vec [7, 8])])
          loadVectors vs "m2" >>= (@?= [(nid 1, vec [3])])
          closeVectors vs,
      testCase "prune removes other models and memories that are gone" $
        withOpsEnv $ \dir _ -> do
          vs <- right =<< openVectors (dir </> "embeddings.sqlite")
          putVectors vs "m1" (nid 1) [vec [1]]
          putVectors vs "m1" (nid 2) [vec [1]]
          putVectors vs "m2" (nid 1) [vec [1]]
          n <- pruneVectors vs "m1" (Set.singleton (nid 1))
          n @?= 2
          loadVectors vs "m1" >>= (@?= [(nid 1, vec [1])])
          loadVectors vs "m2" >>= (@?= [])
          closeVectors vs,
      testCase "the first fingerprint of a key stays, and prune keeps only the key in use" $
        withOpsEnv $ \dir _ -> do
          vs <- right =<< openVectors (dir </> "embeddings.sqlite")
          storedFingerprint vs "m1" >>= (@?= Nothing)
          recordFingerprint vs "m1" "first"
          recordFingerprint vs "m1" "second"
          recordFingerprint vs "m2" "other"
          storedFingerprint vs "m1" >>= (@?= Just "first")
          _ <- pruneVectors vs "m1" Set.empty
          storedFingerprint vs "m1" >>= (@?= Just "first")
          storedFingerprint vs "m2" >>= (@?= Nothing)
          closeVectors vs,
      testCase "putVectorsWithFingerprint writes chunks and fingerprint atomically" $
        withOpsEnv $ \dir _ -> do
          vs <- right =<< openVectors (dir </> "embeddings.sqlite")
          putVectorsWithFingerprint vs "m1" "fp-atomic" (nid 1) [vec [1, 2], vec [3, 4]]
          loadVectors vs "m1" >>= (@?= [(nid 1, vec [1, 2]), (nid 1, vec [3, 4])])
          storedFingerprint vs "m1" >>= (@?= Just "fp-atomic")
          closeVectors vs
    ]

chunkCases :: TestTree
chunkCases =
  testGroup
    "chunks"
    [ testCase "a short text is one chunk" $
        chunkText 10 "short" @?= ["short"],
      testCase "a long text is cut at blank lines, and no chunk is too long" $ do
        let t = "aaaa\n\nbbbb\n\ncccc"
        chunkText 10 t @?= ["aaaa\n\nbbbb", "cccc"]
        all ((<= 10) . T.length) (chunkText 10 t) @?= True,
      testCase "a paragraph longer than a chunk is cut" $
        chunkText 4 "abcdefghij" @?= ["abcd", "efgh", "ij"],
      testCase "the best chunk of a memory gives its rank, and it appears once" $
        rankBySimilarity (vec [1, 0]) [(nid 1, vec [0, 1]), (nid 1, vec [1, 0]), (nid 2, vec [1, 1])] @?= [(nid 1, 1), (nid 2, cosine (vec [1, 0]) (vec [1, 1]))]
    ]

-- Shell paths in these tests can contain spaces or apostrophes.
shellQuote :: FilePath -> Text
shellQuote p = "'" <> T.replace "'" "'\\''" (T.pack p) <> "'"

awaitFile :: FilePath -> IO ()
awaitFile path = do
  r <- timeout 2000000 waitForFile
  assertBool "the process marker appeared" (r == Just ())
  where
    waitForFile = do
      exists <- doesFileExist path
      unless exists (threadDelay 10000 >> waitForFile)

optionalCases :: TestTree
optionalCases =
  testGroup
    "optional embeddings"
    [ testCase "the first failed chunk prevents later command invocations" $
        withTempDir $ \dir -> do
          let calls = dir </> "calls"
          e <- (\x -> x {embMaxChars = 4}) <$> fake ("cat >> " <> shellQuote calls <> "; exit 3")
          r <- Akyuu.Embed.embedText e Document "abcdefghijkl"
          assertBool "the memory failed" (isLeft r)
          readFile calls >>= (@?= "abcd"),
      testCase "all chunks share the configured deadline and no partial vectors are stored" $
        withTempDir $ \dir -> do
          let path = dir </> "embeddings.sqlite"
              completed = dir </> "completed"
              command = "cat >/dev/null; sleep 0.4; printf x >> " <> shellQuote completed <> "; echo '[1]'"
          e <- (\x -> x {embTimeout = 1, embMaxChars = 4}) <$> fake command
          t0 <- getCurrentTime
          Akyuu.Embed.embedOptional path e (nid 1) "abcdefghijklmnop"
          t1 <- getCurrentTime
          assertBool "one deadline, not one timeout per chunk" (diffUTCTime t1 t0 < 1.5)
          completedChunks <- readFile completed
          assertBool "some chunks completed but not the memory" (not (null completedChunks) && length completedChunks < 4)
          bracket (right =<< openVectors path) closeVectors $ \vs ->
            loadVectors vs "fake" >>= (@?= []),
      testCase "a longer configured timeout is capped at five seconds for the whole memory" $
        withTempDir $ \dir -> do
          let path = dir </> "embeddings.sqlite"
          e <- (\x -> x {embTimeout = 30, embMaxChars = 1}) <$> fake "cat >/dev/null; sleep 1; echo '[1]'"
          t0 <- getCurrentTime
          Akyuu.Embed.embedOptional path e (nid 3) "abcdefgh"
          t1 <- getCurrentTime
          assertBool "the optional deadline is capped" (diffUTCTime t1 t0 < 5.5)
          bracket (right =<< openVectors path) closeVectors $ \vs ->
            loadVectors vs "fake" >>= (@?= []),
      testCase "explicit embedding retains a separate timeout for each chunk" $ do
        e <- (\x -> x {embTimeout = 1, embMaxChars = 4}) <$> fake "cat >/dev/null; sleep 0.4; echo '[1]'"
        Akyuu.Embed.embedText e Document "abcdefghijkl" >>= (@?= Right [vec [1], vec [1], vec [1]]),
      testCase "vector write contention cannot add a SQLite busy wait to the deadline" $
        withTempDir $ \dir -> do
          let path = dir </> "embeddings.sqlite"
              completed = dir </> "completed"
          bracket (right =<< openVectors path) closeVectors (const (pure ()))
          e <- (\x -> x {embTimeout = 1}) <$> fake ("cat >/dev/null; printf done > " <> shellQuote completed <> "; echo '[1]'")
          withConnection path $ \other ->
            bracket_ (execute_ other "BEGIN IMMEDIATE") (execute_ other "ROLLBACK") $ do
              t0 <- getCurrentTime
              Akyuu.Embed.embedOptional path e (nid 2) "one chunk"
              t1 <- getCurrentTime
              assertBool "contention is bounded by the whole operation" (diffUTCTime t1 t0 < 1.5)
              readFile completed >>= (@?= "done")
          bracket (right =<< openVectors path) closeVectors $ \vs ->
            loadVectors vs "fake" >>= (@?= [])
    ]

queueCases :: TestTree
queueCases =
  testGroup
    "background embed queue"
    [ testCase "drops jobs when full without blocking or failing writes" $
        withTempDir $ \dir -> do
          let vecPath = dir </> "embeddings.sqlite"
          e <- (\x -> x {embTimeout = 5}) <$> fake "cat >/dev/null; sleep 0.6; echo '[1]'"
          withEmbedQueueOptions 1 50000 500000 vecPath e $ \q -> do
            t0 <- getCurrentTime
            results <- mapM (\k -> offer q (nid k) ("body " <> T.pack (show k))) [1 .. 8]
            t1 <- getCurrentTime
            assertBool "offers stayed non-blocking" (diffUTCTime t1 t0 < 0.25)
            assertBool "at least one offer dropped when full" (False `elem` results),
      testCase "drains a fast job on normal shutdown so vectors persist" $
        withTempDir $ \dir -> do
          let vecPath = dir </> "embeddings.sqlite"
          e <- fake "cat >/dev/null; echo '[1, 2]'"
          withEmbedQueue vecPath e $ \q -> do
            accepted <- offer q (nid 7) "hello world"
            accepted @?= True
          bracket (right =<< openVectors vecPath) closeVectors $ \vs ->
            loadVectors vs "fake" >>= (@?= [(nid 7, vec [1, 2])]),
      testCase "settleSmall skips waiting when backlog exceeds threshold" $
        withTempDir $ \dir -> do
          let vecPath = dir </> "embeddings.sqlite"
          e <- (\x -> x {embTimeout = 5}) <$> fake "cat >/dev/null; sleep 0.6; echo '[1]'"
          withEmbedQueueOptions 8 50000 500000 vecPath e $ \q -> do
            _ <- offer q (nid 1) "a"
            _ <- offer q (nid 2) "b"
            _ <- offer q (nid 3) "c"
            _ <- offer q (nid 4) "d"
            t0 <- getCurrentTime
            settled <- settleSmall q 2 2000000
            t1 <- getCurrentTime
            settled @?= True
            assertBool "settleSmall returned immediately on backlog" (diffUTCTime t1 t0 < 0.25),
      testCase "bounded shutdown cancels and kills TERM-ignoring embedder children" $
        withTempDir $ \dir -> do
          let vecPath = dir </> "embeddings.sqlite"
              ready = dir </> "ready"
              survived = dir </> "survived"
              command =
                "trap '' TERM; (sleep 1; printf survived > "
                  <> shellQuote survived
                  <> ") & printf ready > "
                  <> shellQuote ready
                  <> "; wait"
          e <- (\x -> x {embTimeout = 10}) <$> fake command
          t0Ref <- newIORef =<< getCurrentTime
          withEmbedQueueOptions 4 100000 1000000 vecPath e $ \q -> do
            _ <- offer q (nid 9) "slow body"
            awaitFile ready
            getCurrentTime >>= writeIORef t0Ref
          t1 <- getCurrentTime
          t0 <- readIORef t0Ref
          assertBool "shutdown respected drain+join bound" (diffUTCTime t1 t0 < 2.0)
          threadDelay 1200000
          doesFileExist survived >>= (@?= False),
      testCase "exception skips drain and immediately cancels TERM-ignoring children" $
        withTempDir $ \dir -> do
          let vecPath = dir </> "embeddings.sqlite"
              ready = dir </> "ready"
              survived = dir </> "survived"
              command =
                "trap '' TERM; (sleep 1; printf survived > "
                  <> shellQuote survived
                  <> ") & printf ready > "
                  <> shellQuote ready
                  <> "; wait"
          e <- (\x -> x {embTimeout = 10}) <$> fake command
          t0Ref <- newIORef =<< getCurrentTime
          res <-
            try $
              withEmbedQueueOptions 4 5000000 1000000 vecPath e $ \q -> do
                _ <- offer q (nid 10) "slow body"
                awaitFile ready
                getCurrentTime >>= writeIORef t0Ref
                throwIO (ErrorCall "boom")
          t1 <- getCurrentTime
          t0 <- readIORef t0Ref
          case (res :: Either ErrorCall ()) of
            Left _ -> pure ()
            Right () -> assertFailure "expected ErrorCall"
          assertBool "exception skipped 5s drain" (diffUTCTime t1 t0 < 1.5)
          threadDelay 1200000
          doesFileExist survived >>= (@?= False)
    ]

-- A command that puts a text with "tea" at [1,0] and the rest at [0,1], and a
-- query always at [1,0].
teaCommand :: String
teaCommand = "if [ \"$AKYUU_EMBED_ROLE\" = query ]; then echo '[1,0]'; elif grep -q tea; then echo '[1,0]'; else echo '[0,1]'; fi"

fakeModelConfig :: IO Config
fakeModelConfig = configWithEnv [("AKYUU_EMBED_COMMAND", teaCommand), ("AKYUU_EMBED_MODEL", "fake-tea")]

configWithEnv :: [(String, String)] -> IO Config
configWithEnv extra = do
  base <- getEnvironment
  let keys = map fst extra
      env' = extra <> filter ((`notElem` keys) . fst) base
  either (assertFailure . show) pure =<< loadConfigWithEnv Nothing env'

searchCases :: TestTree
searchCases =
  testGroup
    "search by meaning"
    [ testCase "a memory with no word of the query is found by its meaning" $
        withOpsEnv $ \_ env0 -> do
          cfg <- fakeModelConfig
          let env = env0 {envConfig = cfg}
          a <- right =<< addMemory env (note "Lilly drinks tea every morning" [])
          _ <- right =<< addMemory env (note "The compiler is GHC" [])
          -- The vector of a new memory was made when it was added.
          r <- right =<< searchMemoriesMode env TextOnly defaultSearchOptions "beverage"
          map matchId (matches r) @?= []
          m <- right =<< searchMemoriesMode env MeaningOnly defaultSearchOptions "beverage"
          take 1 (map matchId (matches m)) @?= [a],
      testCase "a query without words finds nothing in any mode, and does not run the command" $
        withOpsEnv $ \dir env0 -> do
          let ran = dir </> "ran"
          cfg <- configWithEnv [("AKYUU_EMBED_COMMAND", "[ \"$AKYUU_EMBED_ROLE\" = document ] || touch " <> T.unpack (shellQuote ran) <> "; echo '[1,0]'"), ("AKYUU_EMBED_MODEL", "fake-any")]
          let env = env0 {envConfig = cfg}
          a <- right =<< addMemory env (note "Lilly drinks tea every morning" [])
          forM_ ["", "   ", "\t\n ", "\0", "\x3000"] $ \q -> do
            forM_ [minBound .. maxBound] $ \mode -> do
              r <- right =<< searchMemoriesMode env mode defaultSearchOptions q
              (q, mode, matches r, corrections r) @?= (q, mode, [], [])
            -- The same without a model: there is nothing to say about one.
            r <- right =<< searchMemoriesMode env0 MeaningOnly defaultSearchOptions q
            (matches r, corrections r) @?= ([], [])
            -- The web view searches by its own path.
            web <- right =<< readSearch env defaultSearchOptions q
            at ["matches"] web @?= Just (toJSON ([] :: [Text]))
          doesFileExist ran >>= (@?= False)
          -- The command does run for a word, so the check above means something.
          m <- right =<< searchMemoriesMode env MeaningOnly defaultSearchOptions "beverage"
          map matchId (matches m) @?= [a]
          doesFileExist ran >>= (@?= True),
      testCase "queued MCP writes return before a slow embedder finishes and settle before semantic search" $
        withOpsEnv $ \dir env -> do
          cfg <- fakeModelConfig
          e <- (\x -> x {embTimeout = 5}) <$> fake "if [ \"$AKYUU_EMBED_ROLE\" = query ]; then echo '[1,0]'; else sleep 0.35; if grep -q tea; then echo '[1,0]'; else echo '[0,1]'; fi; fi"
          withEmbedQueue (dir </> "embeddings.sqlite") e {Akyuu.Embed.embModel = "fake-tea"} $ \q -> do
            let envQ = env {envConfig = cfg, envEmbedding = Queued q}
            t0 <- getCurrentTime
            a <- right =<< addMemory envQ (note "Lilly drinks tea every morning" [])
            t1 <- getCurrentTime
            assertBool "write returned before 350ms embedder finished" (diffUTCTime t1 t0 < 0.25)
            m <- right =<< searchMemoriesMode envQ MeaningOnly defaultSearchOptions "beverage"
            take 1 (map matchId (matches m)) @?= [a],
      testCase "embed fills what is missing, and does it once" $
        withOpsEnv $ \_ env -> do
          _ <- right =<< addMemory env (note "one tea" [])
          _ <- right =<< addMemory env (note "two" [])
          cfg <- fakeModelConfig
          e <- maybe (assertFailure "no embedder") pure (Akyuu.Embed.embedderFromConfig cfg)
          first <- right =<< embedMissing env e
          second <- right =<< embedMissing env e
          (embedded first, embedded second) @?= (2, 0),
      testCase "an outer deadline cancels explicit embedding through its vector-store action" $
        withOpsEnv $ \dir env -> do
          _ <- right =<< addMemory env (note "one memory" [])
          e <- (\x -> x {embTimeout = 10}) <$> fake "sleep 2; echo '[1]'"
          r <- timeout 100000 (embedMissing env e)
          case r of
            Nothing -> pure ()
            Just _ -> assertFailure "the outer deadline did not cancel embedding"
          bracket (right =<< openVectors (dir </> "embeddings.sqlite")) closeVectors $ \vs ->
            loadVectors vs "fake" >>= (@?= []),
      testCase "the older embed.env still works, and the environment wins over it" $
        withOpsEnv $ \dir _ -> do
          let file = dir </> "embed.env"
          writeFile file "# a comment\nexport AKYUU_EMBED_COMMAND=cat\r\nAKYUU_EMBED_QUERY_PREFIX=search_query: \nAKYUU_EMBED_MODEL=from-file\nAKYUU_EMBED_URL=\"http://x\"\n"
          cfg <- configWithEnv [("AKYUU_CONFIG", file), ("AKYUU_EMBED_MODEL", "from-env")]
          es <- maybe (assertFailure "no profile") pure (cfgEmbed cfg)
          (esCommand es, esKey es, esQueryPrefix es) @?= ("cat", "from-env", "search_query: ")
          lookup "AKYUU_EMBED_URL" (esCommandEnv es) @?= Just "http://x",
      testCase "embed warns when the vectors of a key came from another embedder" $
        withOpsEnv $ \_ env -> do
          _ <- right =<< addMemory env (note "one tea" [])
          cfg <- fakeModelConfig
          e <- maybe (assertFailure "no embedder") pure (Akyuu.Embed.embedderFromConfig cfg)
          first <- right =<< embedMissing env e
          again <- right =<< embedMissing env e {embQueryPrefix = "search_query: "}
          (embedChanged first, embedChanged again) @?= (False, True),
      testCase "related topics: text that is alike is listed as similar text, and only above the average" $
        withOpsEnv $ \_ env -> do
          let topic n body = right =<< addUnderRef env (either (error . show) id (mkName n)) (note body [])
          mapM_ (uncurry topic) [("notes/a", "tea at breakfast"), ("notes/b", "tea in the evening"), ("notes/c", "the compiler is GHC"), ("notes/d", "the linker is lld")]
          cfg <- fakeModelConfig
          e <- maybe (assertFailure "no embedder") pure (Akyuu.Embed.embedderFromConfig cfg)
          _ <- right =<< embedMissing env e
          let env' = env {envConfig = cfg}
              related n = map (\r -> (nameText (relName r), relReason r)) <$> relatedTopics env' (either (error . show) id (mkName "policy/tiers")) defaultConfig Set.empty (either (error . show) id (mkName n))
          related "notes/a" >>= (@?= [("notes/b", SimilarText)])
          related "notes/c" >>= (@?= [("notes/d", SimilarText)]),
      testCase "a command that fails leaves a text search, with a note" $
        withOpsEnv $ \_ env -> do
          _ <- right =<< addMemory env (note "plain text about tea" [])
          cfg <- configWithEnv [("AKYUU_EMBED_COMMAND", "exit 1")]
          r <- right =<< searchMemoriesMode env {envConfig = cfg} MeaningOnly defaultSearchOptions "tea"
          length (matches r) @?= 1
          assertBool "has a note" (not (null (corrections r)))
    ]
