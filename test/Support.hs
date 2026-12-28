{-# LANGUAGE OverloadedStrings #-}

-- | Helpers that more than one test module uses.
module Support
  ( withTempDir,
    treeOf,
    assertKilled,
    right,
    must,
    at,
    nid,
    testMemory,
    memWith,
    mem,
    newMem,
    build,
    universe,
    genGraph,
  )
where

import Akyuu.Graph (Edge (Edge), EdgeType, Graph, singleton)
import Akyuu.Id (Id, fromDigest)
import Akyuu.Memory (Memory, mkMemory)
import Akyuu.Ops (NewMemory (NewMemory))
import Control.Concurrent (threadDelay)
import Control.Exception (IOException, try)
import Control.Monad (forM, when)
import Data.Aeson (Value (Object))
import Data.Aeson.Key qualified as K
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.List (isPrefixOf, sort)
import Data.Maybe (fromMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Time (UTCTime)
import Data.Time.Clock.POSIX (posixSecondsToUTCTime)
import System.Directory (doesDirectoryExist, doesFileExist, listDirectory)
import System.FilePath ((</>))
import System.IO.Error (isDoesNotExistError)
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Signals (nullSignal, signalProcess)
import System.Timeout (timeout)
import Test.Tasty.HUnit (assertBool, assertFailure)
import Test.Tasty.QuickCheck (Gen, elements, listOf)

-- A fresh directory for one test. It is removed when the test ends.
withTempDir :: (FilePath -> IO a) -> IO a
withTempDir = withSystemTempDirectory "akyuu-test"

-- Every file under a directory, with its content, in order. The cache files
-- are left out: SQLite can touch its own files (the WAL index) on a read.
treeOf :: FilePath -> IO [(FilePath, BS.ByteString)]
treeOf root = sort <$> go ""
  where
    go rel = do
      names <- listDirectory (root </> rel)
      concat
        <$> forM
          (filter (not . ("cache.sqlite" `isPrefixOf`)) names)
          ( \n -> do
              let r = rel </> n
              isDir <- doesDirectoryExist (root </> r)
              if isDir
                then ((r, "<dir>") :) <$> go r
                else (\bs -> [(r, bs)]) <$> BS.readFile (root </> r)
          )

-- | Check that a process that must be dead never writes its marker file. The
-- pid file names the process. A process that is gone cannot write, so the wait
-- ends as soon as it is gone. One that lives, or that did not write its pid,
-- gets the full time (in microseconds) to show itself.
assertKilled :: Int -> FilePath -> FilePath -> IO ()
assertKilled window pidFile marker = do
  _ <- timeout window gone
  doesFileExist marker >>= assertBool "the process lived on and wrote its marker" . not
  where
    gone = do
      written <- try (BS.readFile pidFile) :: IO (Either IOException BS.ByteString)
      alive <- case written of
        Right bytes | Just (pid, _) <- BC.readInt bytes, pid > 1 -> either (not . isDoesNotExistError) (const True) <$> try (signalProcess nullSignal (fromIntegral pid))
        _ -> pure True
      when alive (threadDelay 5000 >> gone)

-- Take the 'Right' of a result, or fail the test with the error.
right :: (Show e) => Either e a -> IO a
right = either (\e -> assertFailure ("unexpected Left: " ++ show e)) pure

-- 'right' for a value that a test builds, where a 'Left' is a wrong test.
must :: (Show e) => Either e a -> a
must = either (error . show) id

-- The value at a path of object keys.
at :: [Text] -> Value -> Maybe Value
at [] v = Just v
at (k : ks) (Object o) = KM.lookup (K.fromText k) o >>= at ks
at _ _ = Nothing

-- An 'Id' for a small number. Different numbers give different 'Id' values.
nid :: Int -> Id
nid n = fromMaybe (error "nid: not 32 bytes") (fromDigest (BS.replicate 32 (fromIntegral n)))

-- A memory for a test. It stops the test with an error if a field is not
-- valid, so a test never builds a memory that the store would refuse.
testMemory :: Text -> UTCTime -> Text -> Set Edge -> Text -> Memory
testMemory k t a es b = either (error . ("testMemory: " ++) . show) id (mkMemory k t a es b)

-- A fact with this body and these edges, always from the same time.
memWith :: Text -> [Edge] -> Memory
memWith body es = testMemory "fact" (posixSecondsToUTCTime 1791201600) "claude" (Set.fromList es) body

mem :: Text -> Memory
mem body = memWith body []

-- | A new memory with no about-ref links: kind, agent, edges and body.
newMem :: Text -> Text -> Set Edge -> Text -> NewMemory
newMem k a es b = NewMemory k a es b Set.empty

-- A graph from its nodes, each with its edges.
build :: [(Id, [(EdgeType, Id)])] -> Graph
build = foldMap (\(i, es) -> singleton i [Edge k t | (k, t) <- es])

-- The few ids of a random graph, so that its edges often meet.
universe :: [Id]
universe = map nid [0 .. 5]

genGraph :: Gen Graph
genGraph = build <$> listOf ((,) <$> elements universe <*> listOf ((,) <$> elements [minBound .. maxBound] <*> elements universe))
