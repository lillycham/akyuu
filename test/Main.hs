{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import AmendTests (amendTests)
import ArchiveTests (archiveCrashWorker, archiveTests)
import CLITests (cliTests)
import CacheTests (cacheTests)
import CheckTests (checkTests)
import CheckpointTests (checkpointTests)
import CompareTests (compareTests)
import ConfigTests (configTests)
import DisabledTests (disabledTests)
import EmbedTests (embedTests)
import EpisodeTests (episodeTests)
import FsTests (fsTests)
import GCTests (gcTests)
import GraphTests (graphTests)
import IdTests (idTests)
import LevelsTests (levelsTests)
import MCPHttpTests (mcpHttpTests)
import MCPTests (mcpTests)
import MemoryTests (memoryTests)
import MigrationTests (migrationTests)
import OpsTests (opsTests)
import QueryTests (queryTests)
import RecallTests (recallTests)
import RefsTests (refsTests)
import RelatedTests (relatedTests)
import ReplicaInterfaceTests (replicaInterfaceTests)
import ReplicaLogTests (replicaLogTests)
import ReplicaReadTests (replicaReadTests)
import RepositoryTests (repositoryTests)
import ReviewTests (reviewTests)
import SeedTests (seedTests)
import SourceCliTests (sourceCliTests)
import SourceHashTests (sourceHashTests)
import SourceMcpTests (sourceMcpTests)
import SourceTests (sourceTests)
import StoreTests (storeTests)
import SupersedeTests (supersedeTests)
import SyncProcessTests (syncProcessTests)
import SyncTests (syncTests)
import System.Environment (getArgs, setEnv, unsetEnv)
import Test.Tasty (defaultMain, testGroup)
import TierTests (tierTests)
import TopicOpsTests (topicOpsTests)
import TopicTests (topicTests)
import TopicsTests (topicsTests)
import TransportTests (transportTests)
import WebTests (webTests)

main :: IO ()
main = do
  args <- getArgs
  case args of
    ["--archive-crash", root, operation, target, step] -> archiveCrashWorker root operation target step
    _ -> runTests

runTests :: IO ()
runTests = do
  -- The tests must not read the settings of the person that runs them: a
  -- real embedding command would change the results and start a model.
  mapM_ unsetEnv ["AKYUU_DISABLED", "AKYUU_ROOT", "AKYUU_EMBED_COMMAND", "AKYUU_EMBED_MODEL", "AKYUU_EMBED_MIN", "AKYUU_EMBED_TIMEOUT", "AKYUU_EMBED_MAX_CHARS", "AKYUU_EMBED_PROFILE", "AKYUU_EMBED_QUERY_PREFIX", "AKYUU_EMBED_DOCUMENT_PREFIX", "AKYUU_POLICY_REF", "AKYUU_TIERS_REF", "AKYUU_AGENT", "AKYUU_TOPIC_RELATED", "AKYUU_TOPIC_PARALLEL"]
  setEnv "AKYUU_CONFIG" "/nonexistent/akyuu-embed.env"
  defaultMain $ testGroup "akyuu" [idTests, configTests, disabledTests, graphTests, memoryTests, fsTests, storeTests, refsTests, cacheTests, supersedeTests, syncTests, checkpointTests, repositoryTests, gcTests, queryTests, checkTests, amendTests, compareTests, reviewTests, tierTests, topicTests, relatedTests, recallTests, embedTests, episodeTests, levelsTests, opsTests, topicOpsTests, cliTests, mcpTests, mcpHttpTests, webTests, seedTests, sourceTests, sourceCliTests, sourceMcpTests, sourceHashTests, topicsTests, replicaInterfaceTests, replicaReadTests, replicaLogTests, archiveTests, transportTests, migrationTests, syncProcessTests]
