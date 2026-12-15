-- | Configured context from one immutable checkpoint. Unresolved control refs
-- remain data with diagnostics; their bodies are never interpreted as a manifest.
module Akyuu.Sync.Context
  ( ContextOptions (..),
    wantedPlace,
    ContextReport (..),
    configuredContext,
    configuredAt,
    configuredWith,
    resolutionGuard,
    reportJSON,
    renderReport,
  )
where

import Akyuu.Id (Id)
import Akyuu.Id qualified as Id
import Akyuu.Memory (Memory (memBody))
import Akyuu.Refs (Name, nameText)
import Akyuu.Sync.Checkpoint (CheckpointId, checkpointText)
import Akyuu.Sync.Logs (LogPage, LogPageOptions (pageToken), pageJSON, pageUnchecked, pagesToken, renderPage, validatePageOptions, validatePageRange)
import Akyuu.Sync.Repository (Snapshot, snapshotId, snapshotState)
import Akyuu.Sync.State (version)
import Akyuu.Sync.Topics (LocalReplica, ResolutionGuard, TopicError (InvalidInput, LogChanged), TopicHead (headMemory), TopicStatus (Conflicted, LogTopic, Missing, Resolved, TypeConflicted), TopicView (viewHeads, viewName, viewStatus), captureSnapshot, describeError, renderView, topicNames, topicViewAt, viewJSON)
import Akyuu.Sync.Types (Resource (RefResource))
import Akyuu.Tier (Place (Place), describeExpandError, describeTierError, parseManifest, tierNames)
import Akyuu.Tier qualified as Tier
import Control.Monad (when)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (ExceptT (ExceptT), runExceptT, throwE)
import Data.Aeson (Value, object, (.=))
import Data.Containers.ListUtils (nubOrd)
import Data.Either (isRight)
import Data.Text (Text)
import Data.Text qualified as T

data ContextOptions = ContextOptions
  { policyRef :: Name,
    manifestRef :: Name,
    wantedTier :: Text,
    wantedHome :: Text,
    wantedCwd :: Maybe Text,
    extraRefs :: [Name],
    logOptions :: LogPageOptions
  }
  deriving (Eq, Show)

-- | The session place, pairing 'wantedHome' with 'wantedCwd' when a working
-- directory is known.
wantedPlace :: ContextOptions -> Maybe Place
wantedPlace options = Place (wantedHome options) <$> wantedCwd options

data ContextReport = ContextReport
  { contextCheckpoint :: CheckpointId,
    contextTier :: Text,
    contextReady :: Bool,
    contextIssues :: [Text],
    contextEntries :: [TopicView],
    contextLogs :: [LogPage],
    -- | The version of the paged logs. Give it with a later log page.
    contextLogVersion :: Id,
    contextOthers :: [Name],
    availableTiers :: [Text],
    maintenanceReady :: Bool
  }
  deriving (Eq, Show)

configuredContext :: LocalReplica -> ContextOptions -> IO (Either TopicError ContextReport)
configuredContext local options = runExceptT $ do
  snapshot <- ExceptT (captureSnapshot local)
  ExceptT (configuredAt snapshot options)

-- | A later log page must give the log version of page one. Only a change to
-- a paged log, or to the set of paged logs, makes it stale. Writes to other
-- topics do not.
configuredAt :: Snapshot -> ContextOptions -> IO (Either TopicError ContextReport)
configuredAt snapshot options = runExceptT $ do
  ExceptT (pure (validatePageOptions (logOptions options)))
  report <- ExceptT (configuredWith (topicViewAt snapshot) (\name -> pageUnchecked snapshot name (logOptions options)) snapshot options)
  when (maybe False (/= contextLogVersion report) (pageToken (logOptions options))) (throwE LogChanged)
  pure report

-- | Configured context without the log version rule, using caller-provided
-- topic and log-page lookups to avoid duplicate reads from the same snapshot.
configuredWith :: (Name -> IO (Either TopicError TopicView)) -> (Name -> IO (Either TopicError LogPage)) -> Snapshot -> ContextOptions -> IO (Either TopicError ContextReport)
configuredWith viewOf pageOf snapshot options = runExceptT $ do
  ExceptT (pure (validatePageRange (logOptions options)))
  policy <- ExceptT (viewOf (policyRef options))
  manifest <- ExceptT (viewOf (manifestRef options))
  let controlIssues = issues "Policy" policy <> issues "Tier manifest" manifest
      parsed = parseManifest <$> resolvedBody manifest
      parseIssues = case parsed of
        Just (Left err) -> ["The tier manifest is invalid: " <> describeTierError err]
        _ -> []
      expandedResult = case parsed of
        Just (Right tiers) -> Just (Tier.expand tiers (wantedTier options) (wantedPlace options) (extraRefs options))
        _ -> Nothing
      tierIssues = case expandedResult of
        Just (Left err) -> [describeExpandError err]
        _ -> []
      diagnostics = controlIssues <> parseIssues <> tierIssues
      expanded = case (null diagnostics, expandedResult) of
        (True, Just (Right refs)) -> refs
        _ -> extraRefs options
      wanted = nubOrd ([policyRef options, manifestRef options] <> expanded)
      cachedView name
        | name == policyRef options = pure policy
        | name == manifestRef options = pure manifest
        | otherwise = ExceptT (viewOf name)
  entries <- traverse cachedView wanted
  logs <- liftIO (traverse (\view -> do result <- pageOf (viewName view); pure (viewName view, result)) (filter ((== LogTopic) . viewStatus) entries))
  let entryIssues = concatMap (\view -> if viewStatus view == LogTopic then [] else issues "Context" view) (filter (\view -> viewName view `notElem` [policyRef options, manifestRef options]) entries)
      logIssues = ["Context log " <> nameText name <> ": " <> describeError err | (name, Left err) <- logs]
  pure
    ContextReport
      { contextCheckpoint = snapshotId snapshot,
        contextTier = wantedTier options,
        contextReady = null (diagnostics <> entryIssues <> logIssues),
        contextIssues = diagnostics <> entryIssues <> logIssues,
        contextEntries = entries,
        contextLogs = [report | (_, Right report) <- logs],
        contextLogVersion = pagesToken logs,
        contextOthers = filter (`notElem` wanted) (topicNames snapshot),
        availableTiers = case parsed of Just (Right tiers) -> tierNames tiers; _ -> [],
        maintenanceReady = controlsReady policy manifest
      }

-- | Whether the control refs permit maintenance: each is missing or resolved,
-- and a resolved manifest parses. It reads only the two control views.
controlsReady :: TopicView -> TopicView -> Bool
controlsReady policy manifest =
  all ((`elem` [Missing, Resolved]) . viewStatus) [policy, manifest]
    && (viewStatus manifest == Missing || maybe False (isRight . parseManifest) (resolvedBody manifest))

issues :: Text -> TopicView -> [Text]
issues label view = case viewStatus view of
  Resolved -> []
  Missing -> [label <> " ref " <> nameText (viewName view) <> " is missing."]
  Conflicted -> [label <> " ref " <> nameText (viewName view) <> " has concurrent heads. No version was selected."]
  TypeConflicted -> [label <> " ref " <> nameText (viewName view) <> " has a type conflict."]
  LogTopic -> [label <> " ref " <> nameText (viewName view) <> " is a log."]

resolvedBody :: TopicView -> Maybe Text
resolvedBody view = case (viewStatus view, viewHeads view) of
  (Resolved, [entry]) -> Just (memBody (headMemory entry))
  _ -> Nothing

-- | Repairs to the control refs themselves must remain possible. Missing
-- controls permit initial setup; ambiguous or invalid controls block other
-- resolutions. Version dependencies close the check/publication race.
-- The guard reads only the two control refs: the rest of the configured
-- context has no part in the decision, and an unreadable unrelated topic
-- must not block a resolution.
resolutionGuard :: ContextOptions -> Name -> ResolutionGuard
resolutionGuard options target snapshot
  | target `elem` [policyRef options, manifestRef options] = pure (Right [])
  | otherwise = runExceptT $ do
      policy <- ExceptT (topicViewAt snapshot (policyRef options))
      manifest <- ExceptT (topicViewAt snapshot (manifestRef options))
      if not (controlsReady policy manifest)
        then throwE (InvalidInput "Configured policy or tiers are unresolved. Read configured_context and repair the control refs before another resolution.")
        else pure [(RefResource ref, version (snapshotState snapshot) (RefResource ref)) | ref <- nubOrd [policyRef options, manifestRef options]]

reportJSON :: ContextReport -> Value
reportJSON report =
  object
    [ "checkpoint" .= checkpointText (contextCheckpoint report),
      "tier" .= contextTier report,
      "ready" .= contextReady report,
      "maintenance_ready" .= maintenanceReady report,
      "issues" .= contextIssues report,
      "topics" .= map viewJSON (contextEntries report),
      "logs" .= map pageJSON (contextLogs report),
      "log_version" .= Id.render (contextLogVersion report),
      "other_refs" .= map nameText (contextOthers report),
      "available_tiers" .= availableTiers report
    ]

renderReport :: ContextReport -> Text
renderReport report =
  T.unlines
    (["context: " <> contextTier report, "checkpoint: " <> checkpointText (contextCheckpoint report), "log version: " <> Id.render (contextLogVersion report), "ready: " <> if contextReady report then "yes" else "no"] <> contextIssues report)
    <> T.concat (map renderView (filter ((/= LogTopic) . viewStatus) (contextEntries report)))
    <> T.concat (map renderPage (contextLogs report))
