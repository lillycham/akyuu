-- | What the CLI ("Akyuu.CLI") and the MCP server ("Akyuu.MCP") share above
-- "Akyuu.Ops": the defaults of their options, and the operations that both
-- front ends show in the same way.
--
-- A function that returns lines takes the function that writes an id
-- ('Akyuu.Id.render' or 'Akyuu.Render.shortId'), because the CLI shows
-- whole ids and the MCP server shows short ids in its lists.
module Akyuu.Frontend
  ( -- * Defaults
    defaultLogLimit,
    defaultSinceLimit,
    defaultContextBudget,
    defaultContextPage,

    -- * Logs
    readLogWithin,
    walkInterrupted,

    -- * Context
    contextOf,
    contextLines,

    -- * Sessions
    sourceShow,

    -- * Search, links and check
    searchLines,
    neighbourText,
    checkFindings,
  )
where

import Akyuu.Check (CheckOptions, Finding, FindingKind, Severity, filterFindings)
import Akyuu.Episode (Walk (walkEnd), WalkEnd (Interrupted))
import Akyuu.Error (AkyuuError)
import Akyuu.Id (Id)
import Akyuu.Ops (ContextReport, Env, SearchMode, checkStoreWith, contextFor, listRefValues, neighboursOf, readLog, readLogSince, refLinksOf, searchMemoriesMode, sourcePointers)
import Akyuu.Query (SearchOptions)
import Akyuu.Refs (Name)
import Akyuu.Render (heldBy, neighbourLines, refLinkLines, searchLinesWith, sourceShowLines, tierLinesWithin, tierPage)
import Akyuu.Source qualified as Source
import Akyuu.Tier (Place, defaultTier)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (ExceptT (ExceptT), runExceptT)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Time (NominalDiffTime)

-- Defaults ---------------------------------------------------------------

-- | The most episodes that @log@ shows, without @limit@ or @since@.
defaultLogLimit :: Int
defaultLogLimit = 20

-- | The most episodes that @log@ shows with @since@ and without @limit@.
defaultSinceLimit :: Int
defaultSinceLimit = 200

-- | The size of a page of @context@, in characters, when only a page is
-- given.
defaultContextBudget :: Int
defaultContextBudget = 9500

-- | The page of @context@ when only a budget is given.
defaultContextPage :: Int
defaultContextPage = 1

-- Logs -------------------------------------------------------------------

-- | Read a log, newest first: at most this many episodes, or the default,
-- and with an age only the episodes of that last length of time.
readLogWithin :: Env -> Name -> Maybe Int -> Maybe NominalDiffTime -> IO (Either AkyuuError Walk)
readLogWithin env n limit since = case since of
  Nothing -> readLog env n (fromMaybe defaultLogLimit limit)
  Just age -> readLogSince env n (fromMaybe defaultSinceLimit limit) age

-- | Did the walk stop at an episode that could not be read?
walkInterrupted :: Walk -> Bool
walkInterrupted w = case walkEnd w of
  Interrupted _ _ -> True
  _ -> False

-- Context ----------------------------------------------------------------

-- | The context of a tier ('Akyuu.Ops.contextFor'), with 'Akyuu.Tier.defaultTier' when
-- no tier is given.
contextOf :: Env -> Name -> Maybe Text -> Maybe Place -> [Name] -> IO (Either AkyuuError ContextReport)
contextOf env manifest tier = contextFor env manifest (fromMaybe defaultTier tier)

-- | The text of a context: whole, or one page when a budget or a page is
-- given.
contextLines :: Maybe Int -> Maybe Int -> ContextReport -> [Text]
contextLines Nothing Nothing r = tierLinesWithin Nothing r
contextLines budget page r = tierPage (fromMaybe defaultContextBudget budget) (fromMaybe defaultContextPage page) r

-- Sessions ---------------------------------------------------------------

-- | The records of the sessions that a memory came from, with these roots,
-- and 'True' if every session could be shown.
sourceShow :: Env -> [Source.Root] -> Id -> Int -> Int -> IO (Either AkyuuError ([Text], Bool))
sourceShow env roots i before after = runExceptT $ do
  ps <- ExceptT (sourcePointers env i)
  shown <- liftIO (mapM (\(pid, p) -> (,) (pid, p) <$> Source.showPointer roots (Source.Window before after) p) ps)
  pure (concatMap sourceShowLines shown, all (either (const False) (const True) . snd) shown)

-- Search, links and check --------------------------------------------------

-- | Search, and show each hit with the refs that hold it. If the refs cannot
-- be read, the hits show no refs: a search must not fail for that.
searchLines :: (Id -> Text) -> Env -> SearchMode -> SearchOptions -> Text -> IO (Either AkyuuError [Text])
searchLines fmt env mode o q = runExceptT $ do
  r <- ExceptT (searchMemoriesMode env mode o q)
  held <- liftIO (either (const Map.empty) heldBy <$> listRefValues env)
  pure (searchLinesWith fmt held r)

-- | The edges of a memory and its about-ref links, in both directions.
neighbourText :: (Id -> Text) -> Env -> Id -> IO (Either AkyuuError [Text])
neighbourText fmt env i = runExceptT $ do
  ns <- ExceptT (neighboursOf env i)
  ls <- ExceptT (refLinksOf env i)
  pure (neighbourLines fmt ns <> refLinkLines fmt ls)

-- | The findings of @check@ with the roots of this many generations, only of
-- these kinds (none means all) and of this severity or a higher one, and the
-- refs, to name the memories that they hold.
checkFindings :: Env -> Int -> CheckOptions -> [FindingKind] -> Maybe Severity -> IO (Either AkyuuError ([Finding], [(Name, Id)]))
checkFindings env generations o kinds severity = runExceptT $ do
  fs <- filterFindings kinds severity <$> ExceptT (checkStoreWith env generations o)
  rs <- ExceptT (listRefValues env)
  pure (fs, rs)
