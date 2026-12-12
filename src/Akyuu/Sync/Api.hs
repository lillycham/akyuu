-- | The operations of a checkpoint replica that the CLI (@akyuu replica@)
-- and the MCP server (@--tool-set replicated@) share.
--
-- Both front ends turn their input into a 'ReplicaCall' and give it to
-- 'run'. The result is the JSON value of the operation and its text for a
-- person, so the two front ends cannot drift apart: the same call gives the
-- same JSON.
module Akyuu.Sync.Api
  ( ReplicaCall (..),
    run,
  )
where

import Akyuu.Id (Id)
import Akyuu.Id qualified as Id
import Akyuu.Memory (Memory (memBody))
import Akyuu.NewMemory (NewMemory)
import Akyuu.Refs (Name)
import Akyuu.Sync.Context (ContextOptions (extraRefs, logOptions, wantedPlace, wantedTier))
import Akyuu.Sync.Context qualified as Context
import Akyuu.Sync.Logs (LogPageOptions)
import Akyuu.Sync.Logs qualified as Logs
import Akyuu.Sync.Resources qualified as Resources
import Akyuu.Sync.Search qualified as Search
import Akyuu.Sync.State (Version)
import Akyuu.Sync.Topics (LocalReplica, TopicError (InvalidInput), TopicView)
import Akyuu.Sync.Topics qualified as Topics
import Akyuu.Sync.Types (Action, Resource)
import Akyuu.Tier (Place (Place))
import Control.Monad.Trans.Except (ExceptT (ExceptT), except, runExceptT)
import Data.Aeson (Value, encode, object, (.=))
import Data.Bifunctor (first)
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8)

-- | One operation on a replica, with its arguments checked.
data ReplicaCall
  = TopicRead Name
  | TopicCreate Name NewMemory
  | TopicReplace Name Version NewMemory
  | -- | Resolve the heads of a topic: select one ('Left'), or merge them
    -- into a new memory ('Right').
    TopicResolve Name Version (Either Id NewMemory)
  | -- | Resolve a type conflict in favour of the log.
    TopicResolveLog Name Version NewMemory
  | TopicConflicts
  | TopicContext [Name]
  | -- | The configured context: the tier ('Nothing' for the one of the
    -- settings), the directory ('Nothing' for the one of the settings), the
    -- extra refs, and the log pages.
    ConfiguredContext (Maybe Text) (Maybe Text) [Name] LogPageOptions
  | TopicSearch Text Int
  | LogRead Name Int
  | LogAppend Name Version NewMemory
  | LogLevels Name
  | LogSummarise Name Id Int [Id] NewMemory
  | LogResolution Name Int
  | LogTodo Name Int Int
  | LogUnfold Id
  | ResourceRead Resource
  | ResourceWrite Version Action
  deriving (Eq, Show)

-- | Run one call. The result is the JSON value and the text for a person.
--
-- The first argument gives the settings of the configured context. Only a
-- resolution (its guard of the control refs) and 'ConfiguredContext' read
-- them, so a call that needs no settings still works when they cannot be
-- read.
run :: IO (Either TopicError ContextOptions) -> LocalReplica -> ReplicaCall -> IO (Either TopicError (Value, Text))
run settings local call = runExceptT $ case call of
  TopicRead name -> view <$> ExceptT (Topics.readTopic local name)
  TopicCreate name new -> view <$> ExceptT (Topics.createTopic local name new)
  TopicReplace name expected new -> view <$> ExceptT (Topics.replaceTopic local name expected new)
  TopicResolve name expected (Left selected) -> do
    options <- ExceptT settings
    view <$> ExceptT (Topics.selectTopicGuarded (Context.resolutionGuard options name) local name expected selected)
  TopicResolve name expected (Right new) -> do
    options <- ExceptT settings
    view <$> ExceptT (Topics.resolveTopicGuarded (Context.resolutionGuard options name) local name expected new)
  TopicResolveLog name expected new -> do
    options <- ExceptT settings
    view <$> ExceptT (Topics.resolveLogGuarded (Context.resolutionGuard options name) local name expected new)
  TopicConflicts -> context <$> ExceptT (Topics.conflicts local)
  TopicContext names -> context <$> ExceptT (Topics.contextTopics local names)
  ConfiguredContext tier cwd refs pages -> do
    options <- ExceptT settings
    let wanted =
          options
            { wantedTier = fromMaybe (wantedTier options) tier,
              wantedPlace = withDirectory cwd (wantedPlace options),
              extraRefs = refs,
              logOptions = pages
            }
    report <- ExceptT (Context.configuredContext local wanted)
    pure (Context.reportJSON report, Context.renderReport report)
  TopicSearch text limit -> do
    report <- ExceptT (Search.searchTopics local text limit)
    pure (Search.searchJSON report, Search.renderSearch report)
  LogRead name limit -> do
    report <- ExceptT (Logs.readLog local name limit)
    pure (Logs.logJSON report, Logs.renderLog report)
  LogAppend name expected new -> view <$> ExceptT (Logs.appendLog local name expected new)
  LogLevels name -> do
    levels <- ExceptT (Logs.readLevels local name)
    pure (Logs.levelsJSON levels, Id.render (Logs.levelsToken levels))
  LogSummarise name expected level sources new -> view <$> ExceptT (Logs.summarise local name expected level sources new)
  LogResolution name keep -> do
    levels <- ExceptT (Logs.readLevels local name)
    items <- except (first InvalidInput (Logs.resolution keep levels))
    pure (object ["version" .= Id.render (Logs.levelsToken levels), "view" .= Logs.itemsJSON items], T.unlines (map (memBody . Logs.itemMemory) items))
  LogTodo name size keep -> do
    levels <- ExceptT (Logs.readLevels local name)
    runs <- except (first InvalidInput (Logs.todo size keep levels))
    payload (object ["version" .= Id.render (Logs.levelsToken levels), "runs" .= [object ["level" .= level, "sources" .= map Id.render sources] | (level, sources) <- runs]])
  LogUnfold digest -> do
    entries <- ExceptT (Logs.unfold local digest)
    pure (Logs.entriesJSON entries, T.unlines (map (memBody . snd) entries))
  ResourceRead resource -> ExceptT (Resources.readResource local resource) >>= payload
  ResourceWrite expected action -> ExceptT (Resources.writeResource local expected action) >>= payload
  where
    view :: TopicView -> (Value, Text)
    view report = (Topics.viewJSON report, Topics.renderView report)
    context report@(Topics.TopicContext _ views) = (Topics.contextJSON report, T.concat (map Topics.renderView views))
    -- A value with no text of its own: its text is the JSON.
    payload value = pure (value, decodeUtf8 (BL.toStrict (encode value)))

-- | The place of a session in this directory, with the home directory of the
-- settings. No directory keeps the place of the settings.
withDirectory :: Maybe Text -> Maybe Place -> Maybe Place
withDirectory Nothing place = place
withDirectory (Just directory) (Just (Place home _)) = Just (Place home directory)
withDirectory (Just directory) Nothing = Just (Place "" directory)
