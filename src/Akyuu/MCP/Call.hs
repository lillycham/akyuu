-- | The calls of the ordinary, maintenance and topic tools, with their
-- arguments checked. "Akyuu.MCP.Tools" makes them, and "Akyuu.MCP.Run" runs
-- them.
module Akyuu.MCP.Call
  ( ToolCall (..),
    LogArgs (..),
    logArgs,
    ContextArgs (..),
    noContextArgs,
    ReviewArgs (..),
    RememberArgs (..),
    ReplaceArgs (..),
  )
where

import Akyuu.Amend qualified as Amend
import Akyuu.Check (CheckOptions, FindingKind, Severity)
import Akyuu.Levels (LogView (Plain))
import Akyuu.MCP.Args (Draft)
import Akyuu.NewMemory (NewMemory)
import Akyuu.Ops (SearchMode)
import Akyuu.Query (SearchOptions)
import Akyuu.Refs (Name)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Time (NominalDiffTime)

-- | A call of a tool of the ordinary, maintenance or topic set, with its
-- arguments checked. The parameter is the type of the ids that it holds:
-- 'IdSpec' as the agent gave them (a whole id or a prefix), and 'Id' when
-- they are resolved and the call can run ('runTool' does the change).
data ToolCall i
  = CallAdd (Draft i)
  | -- | Add a memory and make a new ref for it.
    CallAddRef Name (Draft i)
  | -- | By id ('Right') or by the current value of a ref ('Left').
    CallGet (Either Name i)
  | -- | The ref, the id that it must point to now, and the new memory.
    CallSupersede Name i (Draft i)
  | CallSearch SearchMode SearchOptions Text
  | CallNeighbours i
  | -- | Compare two memories by their ids.
    CallCompare i i
  | CallReview (ReviewArgs i)
  | -- | Change the text of a ref's memory: the ref, the id that it must
    -- point to now, the agent, and the edits.
    CallAmend Name i (Maybe Text) [Amend.Edit]
  | -- | The ref, and 'True' to show the older values too.
    CallRefGet Name Bool
  | -- | Point a ref at a memory: the ref, the id that it must point to now
    -- ('Nothing' for a new ref), and the id that it will point to.
    CallRefSet Name (Maybe i) i
  | CallRefList
  | -- | Append an episode to a log.
    CallAppend Name (Draft i)
  | CallLog LogArgs
  | -- | A summary at a level of a log: the ref, the level, the sources.
    CallSummarise Name Int [i] NewMemory
  | -- | The sources of a summary.
    CallUnfold i
  | -- | The records of the session that a memory came from: the memory, and
    -- how many records to show before the time and after it.
    CallSourceShow i Int Int
  | CallContext ContextArgs
  | -- | A note for the log of a directory: the directory, the agent (the
    -- server's default if 'Nothing'), and the memory (its agent is not used).
    CallNote (Maybe Text) (Maybe Text) (Draft i)
  | -- | The options, the kinds to show (none means all), and the lowest severity.
    CallCheck CheckOptions [FindingKind] (Maybe Severity)
  | -- | The topic tools. Search for topics: the words, and the most entries
    -- to show.
    CallRecallQuery Text Int
  | -- | Read one topic.
    CallRecallTopic Name
  | CallRemember RememberArgs
  | -- | Add a line to a topic: the topic and the text.
    CallAddTo Name Text
  | -- | Change a part of a topic: the topic and the edits.
    CallRevise Name [Amend.Edit]
  | CallReplace ReplaceArgs
  deriving (Eq, Show, Functor, Foldable, Traversable)

-- | The arguments of @log@.
data LogArgs = LogArgs
  { logRef :: Name,
    -- | The most episodes to show.
    logLimit :: Maybe Int,
    -- | Show the bodies.
    logFull :: Bool,
    -- | Only the episodes of this last length of time.
    logSince :: Maybe NominalDiffTime,
    logView :: LogView
  }
  deriving (Eq, Show)

-- | A plain read of a log, with the defaults.
logArgs :: Name -> LogArgs
logArgs n = LogArgs {logRef = n, logLimit = Nothing, logFull = False, logSince = Nothing, logView = Plain}

-- | The arguments of @context@.
data ContextArgs = ContextArgs
  { -- | The tier ('Nothing' for always).
    ctxTier :: Maybe Text,
    -- | The directory that stands for where the session works.
    ctxCwd :: Maybe Text,
    -- | Extra refs.
    ctxRefs :: [Name],
    -- | The size of a page, in characters.
    ctxBudget :: Maybe Int,
    ctxPage :: Maybe Int
  }
  deriving (Eq, Show)

-- | @context@ with no arguments.
noContextArgs :: ContextArgs
noContextArgs = ContextArgs Nothing Nothing [] Nothing Nothing

-- | The arguments of @review@: two memories, the agent that judged them, and
-- a note.
data ReviewArgs i = ReviewArgs
  { reviewA :: i,
    reviewB :: i,
    reviewAgent :: Text,
    reviewNote :: Text
  }
  deriving (Eq, Show, Functor, Foldable, Traversable)

-- | The arguments of @remember@.
data RememberArgs = RememberArgs
  { remTopic :: Name,
    remKind :: Text,
    remText :: Text,
    -- | The topics that the new memory is about.
    remAbout :: Set.Set Name
  }
  deriving (Eq, Show)

-- | The arguments of @replace@.
data ReplaceArgs = ReplaceArgs
  { repTopic :: Name,
    -- | The version that @recall@ showed, as the agent gave it.
    repVersion :: Text,
    repText :: Text,
    -- | New links. 'Nothing' keeps the links of the old memory.
    repAbout :: Maybe (Set.Set Name)
  }
  deriving (Eq, Show)
