-- | The operations of the program: the layer that the CLI and the MCP server
-- share.
--
-- Each operation joins the modules below it and returns an 'AkyuuError', so
-- the two front ends do the same thing and fail with the same text. The
-- front ends only parse their input and render the results.
--
-- An operation that reads the graph or the text index ('searchMemories',
-- 'neighboursOf') calls 'Akyuu.Cache.sync' first. On a cache that is up to
-- date, 'sync' reads only file names, so it is cheap. Then a memory that
-- another process added is found at once.
module Akyuu.Ops
  ( -- * The environment
    Embedding (..),
    Env (..),
    releasing,
    resolveRoot,
    withEnv,
    withEnvConfig,

    -- * New memories
    NewMemory (..),

    -- * Operations
    addMemory,
    addUnderRef,
    getMemory,
    sourcePointers,
    missing,
    supersedeMemory,
    amendMemory,
    readRef,
    setRefTo,
    listRefNames,
    listRefValues,
    firstLines,
    pinMemory,
    unpinMemory,
    listPinned,
    IdSpec (..),
    parseIdSpec,
    resolveId,
    searchMemories,
    SearchMode (..),
    searchMemoriesMode,
    searchMemoriesWithRefs,
    EmbedReport (..),
    embedMissing,
    pruneEmbeddings,
    meaningFor,
    EvalRow (..),
    evalSearch,
    searchTuning,
    neighboursOf,
    refLinksOf,
    neighboursAndLinks,
    parseDuration,
    dryRunGC,
    runGC,
    reindexCache,
    checkStore,
    checkStoreWith,
    reviewPair,
    appendEpisode,
    readLog,
    readLogSince,
    readLevels,
    summariseLog,
    unfoldMemory,
    unreviewPair,
    listReviewed,
    ContextEntry (..),
    RefOrigin (..),
    ContextReport (..),
    contextFor,
    noteEpisode,
    CompareSide (..),
    CompareReport (..),
    compareMemories,

    -- * Topics
    TopicView (..),
    rememberTopic,
    addToTopic,
    reviseTopic,
    replaceTopic,
    recallTopic,
    relatedTopics,
    recallQuery,

    -- * Init
    initStore,
    policyRefOf,
    tiersRefOf,

    -- * Status
    StatusReport (..),
    EmbedStatus (..),
    statusOf,

    -- * Verify
    VerifyReport (..),
    verifyOk,
    verifyStore,
  )
where

import Akyuu.Amend qualified as Amend
import Akyuu.Cache (Cache, SyncReport, closeCache, openCache)
import Akyuu.Cache qualified as Cache
import Akyuu.Check (CheckOptions, Finding)
import Akyuu.Check qualified as Check
import Akyuu.Compare (Comparison)
import Akyuu.Compare qualified as Compare
import Akyuu.Config qualified as Config
import Akyuu.Embed qualified as Embed
import Akyuu.EmbedQueue (EmbedQueue)
import Akyuu.EmbedQueue qualified as EmbedQueue
import Akyuu.Episode (Walk)
import Akyuu.Episode qualified as Episode
import Akyuu.Error (AkyuuError (AmbiguousPrefix, BadConfig, BadIdSpec, BadInput, BadName, CacheFailed, GCFailed, LogInterrupted, NoRoot, NoSuchPrefix, Pruned, RefFailed, RootMissing, StoreFailed), cache, describe, fromBuild, fromSupersede, gc, pins, refs, snap, store, tombstone)
import Akyuu.Fs (tryAs, tryWith)
import Akyuu.Fts (ftsQuery)
import Akyuu.GC (Policy, RunReport)
import Akyuu.GC qualified as GC
import Akyuu.Graph (Edge (Edge), EdgeType (About, DerivedFrom, Follows, Supersedes), Graph)
import Akyuu.Graph qualified as Graph
import Akyuu.Id (Id)
import Akyuu.Id qualified as Id
import Akyuu.Init qualified as Init
import Akyuu.Levels qualified as Levels
import Akyuu.Memory (Memory (memAboutRefs, memAgent, memBody, memCreated, memEdges, memKind), MemoryParseError, headline)
import Akyuu.Mutation (Mutation, withMutation)
import Akyuu.NewMemory (NewMemory (NewMemory, newAboutRefs, newAgent, newBody, newEdges, newKind), buildMemory, checkField)
import Akyuu.Pins qualified as Pins
import Akyuu.Query (Neighbour, RefLink, SearchOptions, SearchResult)
import Akyuu.Query qualified as Query
import Akyuu.Refs (Expected, Name, Ref (current), RefError, Refs, openRefs)
import Akyuu.Refs qualified as Refs
import Akyuu.Related qualified as Related
import Akyuu.Review (Review (Review))
import Akyuu.Review qualified as Review
import Akyuu.SearchEval qualified as SearchEval
import Akyuu.Snapshot qualified as Snapshot
import Akyuu.Source (Pointer, parsePointer, sourceKind)
import Akyuu.Store (Store, StoreError (BadMemory, Corrupt, NotFound, StoreIO), openStore)
import Akyuu.Store qualified as Store
import Akyuu.Supersede (ReviseError (ReviseFailed, ReviseRefused), SupersedeError (SupersedeRef), supersede, supersedeBy, supersedeFrom)
import Akyuu.Tier (Place, describeExpandError, describeTierError, expand, logRefs, parseManifest, placeLines, placeLog, tierNames)
import Akyuu.Tombstone qualified as Tombstone
import Akyuu.Topic (Entry (Entry))
import Akyuu.Topic qualified as Topic
import Control.Concurrent (threadDelay)
import Control.Concurrent.MVar (MVar, putMVar, takeMVar)
import Control.Exception (bracket, bracket_, finally, uninterruptibleMask_)
import Control.Monad (filterM, foldM, forM, forM_, unless, void, when)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (ExceptT (ExceptT), except, runExceptT, throwE, withExceptT)
import Data.Bifunctor (bimap, first)
import Data.Char (isDigit, isHexDigit)
import Data.Containers.ListUtils (nubOrd)
import Data.Either (partitionEithers)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.List (sort, sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, mapMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (NominalDiffTime, addUTCTime, getCurrentTime)
import Database.SQLite.Simple (SQLError)
import System.Directory (doesDirectoryExist, doesFileExist, doesPathExist)
import System.FilePath ((</>))

-- The environment ------------------------------------------------------

-- | How optional post-write embeddings run for an 'Env'.
data Embedding
  = -- | Run 'Akyuu.Embed.embedOptionalWith' synchronously (CLI and tests).
    Inline
  | -- | Offload to a bounded background worker (MCP server).
    Queued EmbedQueue

-- | An open store, with its refs, its cache, and the loaded configuration.
data Env = Env
  { envStore :: Store,
    envRefs :: Refs,
    envCache :: Cache,
    envConfig :: Config.Config,
    envEmbedding :: Embedding,
    envShingles :: IORef (Map.Map Id (Set Text)),
    -- | How to run a slow step that does not touch the store, the refs or the
    -- cache: the embedding command. A server that holds a lock for each call
    -- lets go of it here ('releasing').
    envOutside :: forall a. IO a -> IO a
  }

-- | An 'Env' for a caller that holds this lock during each call. The embedding
-- command then runs without the lock, so a slow model does not stop the calls
-- of other clients. A write of another client can come in between, which a
-- search permits: it reads the vectors before the command, and the cache after.
releasing :: MVar () -> Env -> Env
releasing lock env = env {envOutside = bracket_ (putMVar lock ()) (uninterruptibleMask_ (takeMVar lock))}

-- | Choose the root directory of the store. This function is pure.
--
-- The @--root@ option comes first, then the @AKYUU_ROOT@ variable. An empty
-- value counts as no value. There is no default directory: a wrong guess
-- would make a new, empty store in a place that the person did not choose.
resolveRoot :: Maybe FilePath -> Maybe String -> Either AkyuuError FilePath
resolveRoot opt env = case filter (not . null) (catMaybes [opt, env]) of
  (r : _) -> Right r
  [] -> Left NoRoot

-- | Open the store, the refs and the cache under a root, loading the config
-- once, and run an action. The cache is closed when the action ends, also if
-- it throws.
--
-- The root directory must exist ('RootMissing'). The function makes the
-- directories inside it (@store@, @trash@, @refs@) if they are not there.
-- A typo in the root then gives an error, and not a new store.
withEnv :: FilePath -> (Env -> IO (Either AkyuuError a)) -> IO (Either AkyuuError a)
withEnv root act = do
  rc <- Config.loadConfig
  case rc of
    Left err -> pure (Left (BadConfig (Config.describeConfigError err)))
    Right cfg -> withEnvConfig root cfg act

-- | Like 'withEnv', using a 'Config.Config' the caller already loaded.
withEnvConfig :: FilePath -> Config.Config -> (Env -> IO (Either AkyuuError a)) -> IO (Either AkyuuError a)
withEnvConfig root cfg act = do
  there <- doesDirectoryExist root
  checkpointMarkers <- traverse (doesPathExist . (root </>)) ["IDENTITY", "CURRENT", "REPLICA"]
  if not there
    then pure (Left (RootMissing root))
    else
      if or checkpointMarkers
        then pure (Left (BadInput "This is a checkpoint repository. Use replica commands or mcp --tool-set replicated."))
        else do
          opened <- runExceptT $ do
            s <- withExceptT StoreFailed (ExceptT (openStore root))
            rs <- withExceptT RefFailed (ExceptT (openRefs root))
            c <- withExceptT CacheFailed (ExceptT (openCache root))
            sh <- liftIO (newIORef Map.empty)
            pure (Env s rs c cfg Inline sh id)
          case opened of
            Left e -> pure (Left e)
            Right env -> act env `finally` closeCache (envCache env)

-- | Hold the shared store mutation lock for a ref operation.
withRefMutation :: Env -> (Mutation -> IO (Either AkyuuError a)) -> IO (Either AkyuuError a)
withRefMutation env = withMutation (Store.storeRoot (envStore env)) (RefFailed Refs.Locked) (RefFailed . Refs.RefIO)

-- | Read a ref, returning 'Nothing' when it does not exist and failing on
-- any other ref error (such as corruption or I/O).
lookupRef :: Env -> Name -> ExceptT AkyuuError IO (Maybe Ref)
lookupRef env n = do
  r <- liftIO (readRef env n)
  case r of
    Right ref -> pure (Just ref)
    Left (RefFailed (Refs.NoSuchRef _)) -> pure Nothing
    Left e -> throwE e

-- New memories ---------------------------------------------------------

-- | 'buildMemory' at the time now.
buildNow :: NewMemory -> ExceptT AkyuuError IO Memory
buildNow n = do
  t <- liftIO getCurrentTime
  except (first fromBuild (buildMemory t n))

-- Operations -----------------------------------------------------------

-- | Add a new memory to the store, and return its 'Id'. No ref changes.
--
-- An edge can point at an 'Id' that is not in the store. The graph allows
-- that, so this function does not check it.
addMemory :: Env -> NewMemory -> IO (Either AkyuuError Id)
addMemory env n = runExceptT $ do
  linkable env n
  m <- buildNow n
  i <- store (Store.add (envStore env) m)
  liftIO (embedNew env i (newBody n))
  pure i

-- | Add a memory and make a new ref for it, in one step. The ref must not
-- exist: to change the memory of a ref, use 'supersedeMemory'. The check comes
-- first, so a refused call adds nothing.
addUnderRef :: Env -> Name -> NewMemory -> IO (Either AkyuuError Id)
addUnderRef env n new = runExceptT $ do
  linkable env new
  m <- buildNow new
  ref <- ExceptT $
    withRefMutation env $ \held ->
      Refs.updateRef held (envRefs env) n Refs.MustBeAbsent createError (fmap (first StoreFailed) (Store.addWith held (envStore env) m))
  let i = current ref
  liftIO (embedNew env i (newBody new))
  pure i
  where
    createError (Refs.Stale _ _) = BadInput ("The ref " <> Refs.nameText n <> " exists. Use supersede to change its memory.")
    createError e = RefFailed e

-- | The error for an 'Id' that is not in the store: 'Pruned' if GC left a
-- tombstone for it, or else 'NotFound'.
--
-- 'Pruned' also holds the memories that replace the deleted one
-- ('Akyuu.Query.resolve'). The graph comes from 'Akyuu.Snapshot.viewGraph',
-- which writes nothing, so a read-only caller can use this. If the graph cannot
-- be read, the set is empty and the error is still 'Pruned'.
missing :: Env -> Id -> ExceptT AkyuuError IO a
missing env i = do
  t <- tombstone (Tombstone.lookupTombstone (envStore env) i)
  case t of
    Nothing -> throwE (StoreFailed (NotFound i))
    Just tomb -> do
      s <- liftIO (Snapshot.viewGraph (envCache env) (envStore env))
      let successors = either (const Set.empty) (Query.resolve i) s
      throwE (Pruned i tomb successors)

-- | Read a memory, and check its hash ('Akyuu.Store.getVerified').
-- A memory that GC deleted gives 'Pruned'.
getMemory :: Env -> Id -> IO (Either AkyuuError Memory)
getMemory env i = runExceptT $ do
  r <- liftIO (Store.getVerified (envStore env) i)
  case r of
    Left (NotFound _) -> missing env i
    Left e -> throwE (StoreFailed e)
    Right m -> pure m

-- | The pointers to agent sessions ("Akyuu.Source") that a memory has. If the
-- memory is a pointer, it is the one. Otherwise they are the memories of kind
-- @source@ that it derives from. A @derived-from@ target that is not there, or
-- is not a pointer, is not one of them. It is an error if there are none, or
-- if a pointer has a body that cannot be read.
sourcePointers :: Env -> Id -> IO (Either AkyuuError [(Id, Pointer)])
sourcePointers env i = runExceptT $ do
  m <- ExceptT (getMemory env i)
  candidates <-
    if memKind m == sourceKind
      then pure [(i, m)]
      else do
        let targets = [t | Edge DerivedFrom t <- Set.toAscList (memEdges m)]
        found <- liftIO (mapM (\t -> fmap ((,) t) <$> getMemory env t) targets)
        pure [(t, x) | Right (t, x) <- found, memKind x == sourceKind]
  case candidates of
    [] -> throwE (BadInput "this memory is not a pointer to a session, and has no derived-from link to one (see akyuu source add)")
    _ -> either (throwE . BadInput) pure (traverse (\(t, x) -> (,) t <$> parsePointer (memBody x)) candidates)

-- | Replace the memory of a ref with a new memory, and return its 'Id'.
--
-- With @Just old@, the ref must still point to @old@
-- ('Akyuu.Supersede.supersedeFrom'). Use it when the memory was written from
-- a read of @old@. With 'Nothing', the function reads the ref first
-- ('Akyuu.Supersede.supersede').
supersedeMemory :: Env -> Name -> Maybe Id -> NewMemory -> IO (Either AkyuuError Id)
supersedeMemory env n old new = runExceptT $ do
  linkable env new
  ExceptT (supersedeUnchecked env n old new)

-- | 'supersedeMemory' without the check of the about-ref links. 'amendMemory'
-- uses it: the links of the old memory stay, also if a ref is gone since.
supersedeUnchecked :: Env -> Name -> Maybe Id -> NewMemory -> IO (Either AkyuuError Id)
supersedeUnchecked env n old new = runExceptT $ do
  m <- buildNow new
  i <- withExceptT fromSupersede . ExceptT $ case old of
    Just o -> supersedeFrom (envStore env) (envRefs env) n o m
    Nothing -> supersede (envStore env) (envRefs env) n m
  liftIO (embedNew env i (newBody new))
  pure i

-- | Change the memory of a ref by edits to its body ('Akyuu.Amend'), and
-- return the new 'Id'. The kind, the agent and the edges of the old memory
-- stay, except the edges of kind supersedes, and the new memory replaces the
-- old one. With an agent, the new memory has that agent.
--
-- With @Just old@, the ref must point to @old@ now. With 'Nothing', the
-- function reads the ref and checks that it has not moved when it writes.
amendMemory :: Env -> Name -> Maybe Id -> Maybe Text -> [Amend.Edit] -> IO (Either AkyuuError Id)
amendMemory env n expected agent es = runExceptT $ do
  cur <- maybe (current <$> ExceptT (readRef env n)) pure expected
  m <- ExceptT (getMemory env cur)
  body <- either (throwE . BadInput . Amend.describeAmend) pure (Amend.applyEdits es (memBody m))
  let new =
        NewMemory
          { newKind = memKind m,
            newAgent = fromMaybe (memAgent m) agent,
            newEdges = withoutSupersedes (memEdges m),
            newBody = body,
            newAboutRefs = memAboutRefs m
          }
  ExceptT (supersedeUnchecked env n (Just cur) new)

-- | The edges of an old memory that a memory which replaces it keeps: all
-- but the @supersedes@ edges. The write adds a new one to the old memory.
withoutSupersedes :: Set Edge -> Set Edge
withoutSupersedes = Set.filter (\(Edge t _) -> t /= Supersedes)

-- | Check that each ref of the about-ref links of a new memory exists. A
-- link to a ref that does not exist resolves to nothing, so a typo would be
-- lost without a word.
linkable :: Env -> NewMemory -> ExceptT AkyuuError IO ()
linkable env n = forM_ (Set.toAscList (newAboutRefs n)) $ \r -> do
  there <- lookupRef env r
  when (there == Nothing) (throwE (BadInput ("The ref " <> Refs.nameText r <> " does not exist. An about-ref link names a ref that exists.")))

-- | Read a ref.
readRef :: Env -> Name -> IO (Either AkyuuError Ref)
readRef env n = runExceptT (refs (Refs.getRef (envRefs env) n))

-- | Move a ref to an 'Id', with the check of 'Expected'.
--
-- "Akyuu.Refs" does not look at the store. This function does: the 'Id' must
-- be in the store, so that no ref points at nothing.
setRefTo :: Env -> Name -> Expected -> Id -> IO (Either AkyuuError Ref)
setRefTo env n ex i =
  withRefMutation env $ \held -> runExceptT $ do
    there <- store (Store.exists (envStore env) i)
    unless there (missing env i)
    ExceptT (Refs.updateRef held (envRefs env) n ex RefFailed (pure (Right i)))

-- | The names of all the refs, sorted.
listRefNames :: Env -> IO (Either AkyuuError [Name])
listRefNames env = runExceptT (sortOn Refs.nameText <$> refs (Refs.listRefs (envRefs env)))

-- | All the refs with the 'Id' that each one points to now, sorted by name.
--
-- A ref that is not valid (a damaged file) is an error for the whole list,
-- like 'readRef'. The person then knows that something is wrong, and not
-- only that one line is missing.
listRefValues :: Env -> IO (Either AkyuuError [(Name, Id)])
listRefValues env = runExceptT $ do
  names <- ExceptT (listRefNames env)
  forM names $ \n -> (,) n . current <$> ExceptT (readRef env n)

-- | The first line of the body of each memory, cut to 80 characters. Reads
-- from the cache when present and falls back to the store for uncached ids.
-- A memory that cannot be read has no entry: this is for a list, which must
-- not fail for one bad memory.
firstLines :: Env -> [Id] -> IO (Map.Map Id Text)
firstLines env is = do
  let unique = Set.toList (Set.fromList is)
  cached <- either (const Map.empty) (Map.map (headline 80 . Cache.sumFirstLine)) <$> Cache.summariesFor (envCache env) unique
  let uncached = filter (`Map.notMember` cached) unique
  extra <- forM uncached $ \i -> do
    r <- getMemory env i
    pure (either (const []) (\m -> [(i, headline 80 (memBody m))]) r)
  pure (Map.union cached (Map.fromList (concat extra)))

-- | Pin a memory, so that GC keeps it. Pinning twice is the same as once.
--
-- "Akyuu.Pins" allows a pin for an object that is not in the store. This
-- function does not: the person gave an id, and an id that nothing has is
-- most likely a typo. It gives the same error as 'setRefTo'.
pinMemory :: Env -> Id -> IO (Either AkyuuError ())
pinMemory env i =
  withMutation (Store.storeRoot (envStore env)) (GCFailed GC.GCLocked) (GCFailed . GC.GCIO) $ \held -> runExceptT $ do
    there <- store (Store.exists (envStore env) i)
    unless there (missing env i)
    pins (Pins.pinWith held (envStore env) i)

-- | Remove a pin. An id that is not pinned is not an error. The memory does
-- not have to be in the store, so a person can remove the pin of a memory
-- that GC deleted.
unpinMemory :: Env -> Id -> IO (Either AkyuuError ())
unpinMemory env i = runExceptT (pins (Pins.unpin (envStore env) i))

-- | All the pinned ids, sorted.
listPinned :: Env -> IO (Either AkyuuError [Id])
listPinned env = runExceptT (Set.toAscList <$> pins (Pins.listPins (envStore env)))

-- Ids that a person typed --------------------------------------------------

-- | An 'Id' as a person gives it: the whole thing, or the start of one.
data IdSpec
  = -- | A whole, valid 'Id'. It needs no look at the store.
    Full Id
  | -- | The start of an 'Id' in the text form: @sha256-@ and some hex
    -- digits. 'resolveId' finds the one memory that it belongs to.
    Prefix Text
  deriving (Eq, Show)

-- | The shortest prefix that 'parseIdSpec' accepts, in hex digits. A shorter
-- prefix would match many memories, and a typo would too easily name the
-- wrong one.
minPrefix :: Int
minPrefix = 4

-- | Read the text of an 'Id' that a person typed. This function is pure.
--
-- A whole 'Id' (@sha256-@ and 64 hex digits) is 'Full'. Otherwise the text
-- is a prefix. The @sha256-@ at the start is optional, so @08d4@ and
-- @sha256-08d4@ are the same prefix. The prefix needs at least 'minPrefix'
-- hex digits. Upper case is read as lower case.
--
-- Anything else is 'BadIdSpec'.
parseIdSpec :: Text -> Either AkyuuError IdSpec
parseIdSpec t = case Id.parse t of
  Right i -> Right (Full i)
  Left _
    | T.length digits == 64 && T.all isHexDigit digits ->
        either (const (Left (BadIdSpec t))) (Right . Full) (Id.parse ("sha256-" <> digits))
    | T.length digits >= minPrefix && T.length digits < 64 && T.all isHexDigit digits ->
        Right (Prefix ("sha256-" <> digits))
    | otherwise -> Left (BadIdSpec t)
  where
    digits = T.toLower (fromMaybe t (T.stripPrefix "sha256-" t))

-- | Find the 'Id' that a person meant.
--
-- A 'Full' id is returned as it is: the store is not asked, so a memory that
-- GC deleted still gives its own error ('Pruned') at the next step. A
-- 'Prefix' is matched against the memories that are in the store now.
-- Returns 'NoSuchPrefix' if none matches, and 'AmbiguousPrefix' (with the
-- first five matches) if more than one does.
resolveId :: Env -> IdSpec -> IO (Either AkyuuError Id)
resolveId _ (Full i) = pure (Right i)
resolveId env (Prefix p) = runExceptT $ do
  ids <- store (Store.listPrefix (envStore env) p)
  case sort ids of
    [] -> throwE (NoSuchPrefix p)
    [i] -> pure i
    is -> throwE (AmbiguousPrefix p (take 5 is))

-- | Read a length of time as a person types it: a whole number and a unit,
-- like @30m@, @1h@ or @7d@. The units are @s@, @m@, @h@ and @d@.
-- This function is pure.
--
-- The unit is not optional, so @30@ is an error and not a guess.
parseDuration :: Text -> Either AkyuuError NominalDiffTime
parseDuration t = case T.span isDigit t of
  (ds, u)
    | not (T.null ds),
      Just k <- lookup u units ->
        Right (fromInteger (read (T.unpack ds)) * k)
  _ -> Left (BadInput (quote t <> " is not a length of time. Use a number and a unit: s, m, h or d, for example 30m, 1h or 7d."))
  where
    units = [("s", 1), ("m", 60), ("h", 3600), ("d", 86400)]
    quote x = "'" <> x <> "'"

-- | Make the cache match the store.
synced :: Env -> ExceptT AkyuuError IO ()
synced env = () <$ cache (Cache.sync (envCache env) (envStore env))

-- | Search the memories ('Akyuu.Query.search'), after a sync of the cache.
searchMemories :: Env -> SearchOptions -> Text -> IO (Either AkyuuError SearchResult)
searchMemories env = searchMemoriesMode env Fused

-- | Give a new memory a vector for the next search, if a command is set.
-- Command and persistence failures are best effort; cancellation propagates.
-- Configuration, all chunks and the write share at most 5 seconds.
-- @akyuu embed@ fills what this missed.
-- | Embed one new memory, using the config loaded in 'Env' (inline or via
-- the background worker when running under MCP).
embedNew :: Env -> Id -> Text -> IO ()
embedNew env i body = case envEmbedding env of
  Inline -> Embed.embedOptionalWith (Embed.vectorsPath (Store.storeRoot (envStore env))) (envConfig env) i body
  Queued q -> void (EmbedQueue.offer q i body)

-- | What a search uses: only the words ('TextOnly'), the words and the
-- meaning together ('Fused'), or only the meaning ('MeaningOnly'). The last
-- two need an embedding command ('Akyuu.Embed'); without one, or if it fails,
-- the search is a text search and the result says why.
data SearchMode = TextOnly | Fused | MeaningOnly
  deriving (Eq, Show, Enum, Bounded)

-- | 'searchMemories' with a mode.
searchMemoriesMode :: Env -> SearchMode -> SearchOptions -> Text -> IO (Either AkyuuError SearchResult)
searchMemoriesMode env mode o q = fmap fst <$> searchMemoriesWithRefs env mode o q

-- | 'searchMemoriesMode' returning the ref values read after any embedder
-- wait, so callers that render ref names only scan @refs/@ once without
-- observing stale ref values from before 'envOutside' released the lock.
searchMemoriesWithRefs :: Env -> SearchMode -> SearchOptions -> Text -> IO (Either AkyuuError (SearchResult, Either AkyuuError [(Name, Id)]))
searchMemoriesWithRefs env mode o q = runExceptT $ do
  (sem, notes) <- liftIO (if mode == TextOnly then pure (Nothing, []) else meaningFor env (mode == MeaningOnly) q)
  synced env
  refsRes <- liftIO (listRefValues env)
  t <- liftIO (searchTuningWith refsRes)
  r <- cache (Query.searchWith (envCache env) t {Query.tuneSemantic = sem} o q)
  linked <- if Query.searchHops o >= 1 && About `Set.member` Query.searchFollow o then linkedFromWith env refsRes (map Query.matchId (Query.matches r)) else pure Set.empty
  let hits = Set.fromList (map Query.matchId (Query.matches r))
  pure (r {Query.corrections = Query.corrections r <> notes, Query.context = Query.context r <> (linked `Set.difference` hits)}, refsRes)

-- | The memories that the about-ref links of these memories reach now: the
-- current value of each ref. A ref that does not exist reaches nothing.
linkedFromWith :: Env -> Either AkyuuError [(Name, Id)] -> [Id] -> ExceptT AkyuuError IO (Set Id)
linkedFromWith env refsRes is = do
  ms <- liftIO (traverse (Store.get (envStore env)) is)
  let names = Set.unions [memAboutRefs m | Right m <- ms]
  if Set.null names
    then pure Set.empty
    else do
      values <- Map.fromList <$> except refsRes
      pure (Set.fromList (mapMaybe (`Map.lookup` values) (Set.toList names)))

-- | Open the table of vectors of this store for an action. When a background
-- embedding queue is active, waits briefly (up to 1 second) for a small
-- healthy backlog (at most 2 pending jobs) to settle so interactive reads
-- observe recent writes without stalling behind a large backlog or failing model.
withVectors :: Env -> (Embed.VectorStore -> IO a) -> IO (Either Text a)
withVectors env act = do
  case envEmbedding env of
    Inline -> pure ()
    Queued q -> void (envOutside env (EmbedQueue.settleSmall q 2 1000000))
  -- Only expected I/O and SQLite failures become a fallback; cancellation
  -- must still reach the caller. Bracket the open result to close on timeout.
  r <-
    tryAs (\e -> T.pack (show (e :: SQLError))) $
      tryWith (T.pack . show) $
        bracket
          (Embed.openVectors (Embed.vectorsPath (Store.storeRoot (envStore env))))
          (either (const (pure ())) Embed.closeVectors)
          (either (pure . Left) (fmap Right . act))
  pure (either Left (either Left id) r)

-- | Run a vector-table action with the configured embedder, if one is set.
withConfiguredVectors :: Env -> (Embed.Embedder -> Embed.VectorStore -> IO a) -> IO (Maybe (Embed.Embedder, Either Text a))
withConfiguredVectors env act = case Embed.embedderFromConfig (envConfig env) of
  Nothing -> pure Nothing
  Just e -> Just . (e,) <$> withVectors env (act e)

-- | The memories nearest to a query in meaning, if the embedding command is
-- set and works. The other result is the notes for the person.
--
-- A query without words has no meaning to be near to, but a model gives it a
-- vector all the same, and every memory would be a hit. So it ranks nothing,
-- and the command does not run: each mode then finds what a text search does.
meaningFor :: Env -> Bool -> Text -> IO (Maybe Query.Semantic, [Cache.Correction])
meaningFor _ only q | T.null (ftsQuery q) = pure (Just (Query.Semantic [] only), [])
meaningFor env only q = do
  loaded <- withConfiguredVectors env (\e vs -> Embed.loadVectors vs (Embed.embModel e))
  case loaded of
    Nothing -> pure (Nothing, [Cache.MeaningUnavailable "No embedding profile is set (see akyuu config)." | only])
    Just (_, Left why) -> unavailable why
    Just (_, Right []) -> unavailable "No memory has a vector yet. Run: akyuu embed"
    Just (e, Right vs) -> do
      r <- envOutside env (Embed.runEmbedder e Embed.QueryText q)
      let minScore = fromMaybe (-1) (Embed.embMin e)
      case r of
        Left why -> unavailable why
        Right v -> do
          let ids = take 20 [i | (i, s) <- Embed.rankBySimilarity v vs, s >= minScore]
          pure (Just (Query.Semantic ids only), [])
  where
    unavailable why = pure (Nothing, [Cache.MeaningUnavailable why])

-- | What 'embedMissing' did.
data EmbedReport = EmbedReport
  { -- | Memories that got a vector now.
    embedded :: Int,
    -- | Memories that had one already.
    already :: Int,
    -- | Memories that could not be embedded, with the reason.
    embedFailed :: [(Id, Text)],
    -- | Whether the vectors of the key were made by an embedder with another
    -- fingerprint: then the model changed, but the key did not.
    embedChanged :: Bool
  }
  deriving (Eq, Show)

-- | Give a vector to each memory of the store that has none for the model
-- of the embedder. It stops after 3 failures in a row, because then the
-- command is most likely down.
embedMissing :: Env -> Embed.Embedder -> IO (Either AkyuuError EmbedReport)
embedMissing env e = runExceptT $ do
  ids <- store (Store.list (envStore env))
  r <- liftIO $ withVectors env $ \vs -> do
    have <- Embed.storedIds vs (Embed.embModel e)
    known <- Embed.storedFingerprint vs (Embed.embModel e)
    let fp = Embed.fingerprint e
        changed = maybe False (/= fp) known
    Embed.recordFingerprint vs (Embed.embModel e) fp
    let todo = [i | i <- sort ids, i `Set.notMember` have]
        loop n bad _ [] = pure (n, reverse bad)
        loop n bad run (i : is)
          | run >= (3 :: Int) = pure (n, reverse bad)
          | otherwise = do
              m <- getMemory env i
              case m of
                Left _ -> loop n bad run is
                Right mem -> do
                  v <- Embed.embedText e Embed.Document (memBody mem)
                  case v of
                    Right vecs -> Embed.putVectors vs (Embed.embModel e) i vecs >> loop (n + 1) bad 0 is
                    Left why -> loop n ((i, why) : bad) (run + 1) is
    (n, bad) <- loop (0 :: Int) [] 0 todo
    pure (EmbedReport n (Set.size have) bad changed)
  either (throwE . BadInput) pure r

-- | Remove the vectors of other models and of memories that are gone. Returns
-- the number of memories whose vectors were removed.
pruneEmbeddings :: Env -> Embed.Embedder -> IO (Either AkyuuError Int)
pruneEmbeddings env e = runExceptT $ do
  ids <- store (Store.list (envStore env))
  r <- liftIO (withVectors env (\vs -> Embed.pruneVectors vs (Embed.embModel e) (Set.fromList ids)))
  either (throwE . BadInput) pure r

-- | One case of a search set, with the refs that each mode found.
data EvalRow = EvalRow
  { evalCase :: SearchEval.Case,
    evalFound :: [(SearchMode, [Text])]
  }
  deriving (Eq, Show)

-- | Run the cases of a set (the memory of a ref, 'Akyuu.SearchEval') in each
-- mode, and name the refs that hold the hits. The set itself is left out
-- (it has the words of every query), and so is a hit that no ref holds now
-- (an old version, or an episode of a log). The caller takes the first @k@
-- of the names. The search asks for 5 times @k@ hits first, so that the left
-- out hits do not empty the list.
evalSearch :: Env -> Name -> Int -> IO (Either AkyuuError [EvalRow])
evalSearch env setRef k = runExceptT $ do
  ref <- ExceptT (readRef env setRef)
  m <- ExceptT (getMemory env (current ref))
  held <- ExceptT (listRefValues env)
  let names = Map.fromListWith (flip (<>)) [(i, [Refs.nameText n]) | (n, i) <- held]
      opts = Query.defaultSearchOptions {Query.searchLimit = 5 * k}
      self = current ref
  forM (SearchEval.parseCases (memBody m)) $ \c -> do
    found <- forM [minBound .. maxBound] $ \mode -> do
      r <- ExceptT (searchMemoriesMode env mode opts (SearchEval.caseQuery c))
      pure (mode, concatMap (\h -> if Query.matchId h == self then [] else Map.findWithDefault [] (Query.matchId h) names) (Query.matches r))
    pure (EvalRow c found)

-- | How a search of this store forgives and ranks: fuzzy on, a memory that a
-- ref holds ranks higher, and a newer one ranks higher. If the refs cannot be
-- read, the ranking does not use them: a search must not fail for that.
searchTuning :: Env -> IO Query.Tuning
searchTuning env = listRefValues env >>= searchTuningWith

searchTuningWith :: Either AkyuuError [(Name, Id)] -> IO Query.Tuning
searchTuningWith refsRes = do
  now <- getCurrentTime
  let held = either (const Set.empty) (Set.fromList . map snd) refsRes
  pure Query.defaultTuning {Query.tuneBoost = Query.Boost {Query.boostNow = Just now, Query.boostHeld = held}}

-- | The edges of a memory ('Akyuu.Query.neighbourList'), after a sync of
-- the cache.
--
-- An 'Id' that is not a memory and that no edge points at gives an error
-- ('NotFound' or 'Pruned'), and not an empty list. A dangling target that
-- some memory points at gives its edges.
neighboursOf :: Env -> Id -> IO (Either AkyuuError [Neighbour])
neighboursOf env i = runExceptT $ do
  synced env
  g <- cache (Cache.loadGraph (envCache env))
  let ns = Query.neighbourList i g
  if null ns && not (i `Set.member` Graph.nodes g)
    then missing env i
    else pure ns

-- | The about-ref links of every memory in the store, from the cache after a
-- sync. A memory with no links has no entry.
aboutRefLinks :: Env -> IO (Either AkyuuError (Map.Map Id (Set Name)))
aboutRefLinks env = runExceptT $ do
  synced env
  cache (Cache.loadAboutRefs (envCache env))

-- | The about-ref links of a memory, in both directions
-- ('Akyuu.Query.refLinkList'). An 'Id' that is not a memory has none: call
-- 'neighboursOf' first for the error.
refLinksOf :: Env -> Id -> IO (Either AkyuuError [RefLink])
refLinksOf env i = runExceptT $ do
  links <- ExceptT (aboutRefLinks env)
  values <- ExceptT (listRefValues env)
  pure (Query.refLinkList i links (Map.fromList values))

-- | Both edges and about-ref links of a memory, syncing the cache once.
neighboursAndLinks :: Env -> Id -> IO (Either AkyuuError ([Neighbour], [RefLink]))
neighboursAndLinks env i = runExceptT $ do
  synced env
  g <- cache (Cache.loadGraph (envCache env))
  let ns = Query.neighbourList i g
  when (null ns && not (i `Set.member` Graph.nodes g)) (void (missing env i))
  links <- cache (Cache.loadAboutRefs (envCache env))
  values <- ExceptT (listRefValues env)
  pure (ns, Query.refLinkList i links (Map.fromList values))

-- | The plan of a GC run now, with this policy. This writes nothing.
dryRunGC :: Env -> Policy -> IO (Either AkyuuError (Set Id))
dryRunGC env p = runExceptT (gc (GC.dryRun (envCache env) (envStore env) (envRefs env) p Set.empty))

-- | One whole GC run now, with this policy ('Akyuu.GC.collect').
runGC :: Env -> Policy -> IO (Either AkyuuError RunReport)
runGC env p = runExceptT $ do
  r <- gc (GC.collect (envCache env) (envStore env) (envRefs env) p Set.empty)
  -- A review of a memory that is gone has no use. Hold the mutation lock so
  -- a concurrent writer cannot add and review a memory between Store.list and
  -- Review.prune. A failure here is not a failure of the run: the files stay
  -- and the next run tries again.
  _ <-
    liftIO $
      withMutation (Store.storeRoot (envStore env)) () (const ()) $ \_ -> do
        present <- Store.list (envStore env)
        either (const (pure (Right ()))) (fmap (const (Right ())) . Review.prune (envStore env) . Set.fromList) present
  pure r

-- | Throw the cache away and read the whole store again.
reindexCache :: Env -> IO (Either AkyuuError SyncReport)
reindexCache env = runExceptT (cache (Cache.reindex (envCache env) (envStore env)))

-- | Write the first memories of a store, if they are not there: the policy
-- under its ref and the manifest under its ref. A ref that exists is kept as
-- it is. Returns one line for each ref: what was done.
initStore :: Env -> Name -> Name -> IO (Either AkyuuError [Text])
initStore env policyRef manifestRef = runExceptT $ do
  logRef <- either (throwE . BadInput . T.pack . show) pure (Refs.mkName "me/log")
  let one n body kind = do
        there <- lookupRef env n
        case there of
          Just _ -> pure ("kept " <> Refs.nameText n <> " (it exists)")
          Nothing -> do
            i <- ExceptT (addUnderRef env n NewMemory {newKind = kind, newAgent = "akyuu", newEdges = Set.empty, newBody = body, newAboutRefs = Set.empty})
            pure ("made " <> Refs.nameText n <> " " <> Id.render i)
  a <- one policyRef Init.defaultPolicy "instruction"
  b <- one manifestRef (Init.defaultManifest (Refs.nameText policyRef) (Refs.nameText logRef)) "instruction"
  pure [a, b]

-- | A short report of the setup, for a person who wants to know whether
-- everything works (@akyuu status@). It reads; it writes nothing, and it does
-- not run the embedding command.
data StatusReport = StatusReport
  { stRoot :: FilePath,
    stMemories :: Int,
    stRefs :: Int,
    stPins :: Int,
    -- | The ref of the manifest and what is wrong with it, or its tiers and the
    -- number of at and log lines.
    stManifest :: (Name, Either Text ([Text], (Int, Int))),
    -- | The ref of the policy and whether it exists.
    stPolicy :: (Name, Bool),
    -- | Search by meaning. 'Nothing' if no profile is set.
    stEmbed :: Maybe EmbedStatus,
    -- | Whether the root is a git repository (akyuu-version).
    stGit :: Bool,
    -- | The config file, if one was read, and how many notes it has (see
    -- @akyuu config@).
    stConfig :: (Maybe FilePath, Int)
  }
  deriving (Eq, Show)

-- | The search by meaning of a 'StatusReport'.
data EmbedStatus = EmbedStatus
  { -- | The name of the profile.
    ebProfile :: Text,
    -- | The key of its vectors.
    ebKey :: Text,
    -- | How many memories have vectors for the key, or why that is unknown.
    ebVectors :: Either Text Int,
    -- | Whether the vectors of the key were made by an embedder with another
    -- fingerprint (the model changed, but the key did not).
    ebChanged :: Bool
  }
  deriving (Eq, Show)

-- | Gather a 'StatusReport'. The manifest and the policy are named by the
-- caller (the defaults or the environment).
statusOf :: Env -> FilePath -> Name -> Name -> IO (Either AkyuuError StatusReport)
statusOf env root manifestRef policyRef = runExceptT $ do
  ids <- store (Store.list (envStore env))
  rs <- ExceptT (listRefValues env)
  pins' <- ExceptT (listPinned env)
  manifest <- liftIO $ do
    r <- runExceptT (lookupRef env manifestRef)
    case r of
      Right Nothing -> pure (Left "no such ref: context has no tiers.")
      Left e -> pure (Left (describe e))
      Right (Just ref) -> do
        m <- getMemory env (current ref)
        pure $ case m of
          Left e -> Left (describe e)
          Right mem -> case parseManifest (memBody mem) of
            Left e -> Left (describeTierError e)
            Right mf -> Right (tierNames mf, placeLines mf)
  let policyThere = policyRef `elem` map fst rs
      cfg = envConfig env
  emb <- liftIO $ do
    loaded <- withConfiguredVectors env $ \e vs -> do
      n <- Set.size . Set.intersection (Set.fromList ids) <$> Embed.storedIds vs (Embed.embModel e)
      known <- Embed.storedFingerprint vs (Embed.embModel e)
      pure (n, maybe False (/= Embed.fingerprint e) known)
    pure $ case loaded of
      Nothing -> Nothing
      Just (e, r) -> Just (EmbedStatus (Embed.embProfile e) (Embed.embModel e) (fst <$> r) (either (const False) snd r))
  git <- liftIO (doesDirectoryExist (root </> ".git"))
  pure
    StatusReport
      { stRoot = root,
        stMemories = length ids,
        stRefs = length rs,
        stPins = length pins',
        stManifest = (manifestRef, manifest),
        stPolicy = (policyRef, policyThere),
        stEmbed = emb,
        stGit = git,
        stConfig = (Config.cfgFile cfg, length (Config.cfgNotes cfg))
      }

-- Verify ---------------------------------------------------------------

-- | What 'verifyStore' found. Each list is sorted.
data VerifyReport = VerifyReport
  { -- | How many objects the store has.
    checkedObjects :: Int,
    -- | Objects whose content does not hash to their name.
    corruptObjects :: [Id],
    -- | Objects that hash right but are not valid memories.
    unreadableObjects :: [(Id, MemoryParseError)],
    -- | Targets of edges that are not in the store, have no tombstone, and
    -- are not in the trash. This means damage.
    missingTargets :: [Id],
    -- | Targets of edges that GC moved to the trash and has not deleted yet.
    -- This is normal: it lasts until the trash TTL has passed.
    trashedTargets :: [Id],
    -- | Targets of edges that GC deleted. This is normal: a newer memory
    -- keeps its edge to an old one after GC.
    prunedTargets :: [Id],
    -- | Refs that cannot be read.
    badRefs :: [(Name, RefError)],
    -- | Refs whose current value is not in the store.
    refsToMissing :: [(Name, Id)]
  }
  deriving (Eq, Show)

-- | Is the store sound? Pruned targets are normal, so they do not count.
verifyOk :: VerifyReport -> Bool
verifyOk r =
  null (corruptObjects r)
    && null (unreadableObjects r)
    && null (missingTargets r)
    && null (badRefs r)
    && null (refsToMissing r)

-- | Check the whole store: every object, every edge and every ref.
--
-- The function reads and hashes each object ('Akyuu.Store.getVerified'). It
-- builds the graph from the objects that it read, and not from the cache, so
-- a damaged cache cannot hide a problem. An object that GC moves away during
-- the check is skipped. The function is slow on a big store.
verifyStore :: Env -> IO (Either AkyuuError VerifyReport)
verifyStore env = runExceptT $ do
  let s = envStore env
  ids <- store (Store.list s)
  results <- liftIO (traverse (\i -> (,) i <$> Store.getVerified s i) ids)
  let (bad, good) = partitionEithers (map classify results)
      g = foldMap nodeGraph good :: Graph
      corrupt = [i | (i, Corrupt _) <- bad]
      unreadable = [(i, p) | (i, BadMemory _ p) <- bad]
      others = [e | (_, e) <- bad, not (isKnown e)]
  case others of
    (e : _) -> throwE (StoreFailed e)
    [] -> pure ()
  tombs <- traverse (\i -> (,) i <$> tombstone (Tombstone.lookupTombstone s i)) (Set.toAscList (Graph.dangling g `Set.difference` Set.fromList ids))
  -- GC moves an object to the trash first, and writes its tombstone when it
  -- deletes the file. In between, the object has neither file nor tombstone.
  inTrash <- liftIO (Set.fromList <$> filterM (doesFileExist . Store.trashPath s) [i | (i, Nothing) <- tombs])
  names <- refs (Refs.listRefs (envRefs env))
  refResults <- liftIO (traverse (\n -> (,) n <$> Refs.getRef (envRefs env) n) names)
  let badR = [(n, e) | (n, Left e) <- refResults]
  toMissing <-
    catMaybes
      <$> traverse
        ( \(n, r) -> do
            there <- store (Store.exists s (current r))
            pure (if there then Nothing else Just (n, current r))
        )
        [(n, r) | (n, Right r) <- refResults]
  pure
    VerifyReport
      { checkedObjects = length ids,
        corruptObjects = sort corrupt,
        unreadableObjects = sortOn fst unreadable,
        missingTargets = [i | (i, Nothing) <- tombs, i `Set.notMember` inTrash],
        trashedTargets = [i | (i, Nothing) <- tombs, i `Set.member` inTrash],
        prunedTargets = [i | (i, Just _) <- tombs],
        badRefs = sortOn (Refs.nameText . fst) badR,
        refsToMissing = sortOn (Refs.nameText . fst) toMissing
      }
  where
    -- A vanished object (GC moved it) is neither good nor bad.
    classify (i, Left e) = case e of
      NotFound _ -> Right Nothing
      _ -> Left (i, e)
    classify (i, Right m) = Right (Just (i, m))
    -- The node is the name of the file, as in Cache.sync. A damaged object is
    -- in the store but is not a node, so the dangling set leaves it out.
    nodeGraph Nothing = mempty
    nodeGraph (Just (i, m)) = Graph.singleton i (Set.toList (memEdges m))
    isKnown (Corrupt _) = True
    isKnown (BadMemory _ _) = True
    isKnown _ = False

-- Check ----------------------------------------------------------------

-- | The findings of 'Akyuu.Check.check' for this store.
--
-- It writes nothing, and it does not sync the cache: the graph comes from
-- 'Akyuu.Snapshot.viewGraph', which adds the objects that the cache lacks. The
-- bodies come from the store. An object that cannot be read is left out of
-- the bodies, so no text check sees it: 'verifyStore' reports it. The roots
-- are the refs and pins, with the default number of generations of
-- @akyuu gc@ ('checkStoreWith' takes another number).
-- The about-ref links come from the same reads, and the refs from their
-- current values.
checkStore :: Env -> CheckOptions -> IO (Either AkyuuError [Finding])
checkStore env = checkStoreWith env (GC.keepGenerations GC.defaultPolicy)

-- | 'checkStore' with the roots of @akyuu gc --keep-generations N@: each ref
-- keeps its current value and this many older values. Then @check@ and @gc@
-- agree on what nothing keeps.
checkStoreWith :: Env -> Int -> CheckOptions -> IO (Either AkyuuError [Finding])
checkStoreWith env generations o = runExceptT $ do
  let s = envStore env
  g <- snap (Snapshot.viewGraph (envCache env) s)
  roots <- gc (GC.readRoots GC.defaultPolicy {GC.keepGenerations = generations} (envRefs env) s)
  judged <- either (const []) (map fst) <$> liftIO (Review.listReviews s)
  (bodies, links) <- liftIO (foldM readHead (Map.empty, Map.empty) (Set.toAscList (Graph.heads g)))
  values <- ExceptT (listRefValues env)
  pure (Check.check o (Check.Inputs g bodies roots (Set.fromList judged) links (Map.fromList values)))
  where
    -- Keep only the fields used by check. A list of full Memory values here
    -- also retains their decoded edges and headers while the body and link
    -- maps are built.
    readHead (!bodies, !links) i = do
      memory <- either (const Nothing) Just <$> Store.get (envStore env) i
      case memory of
        Nothing -> pure (bodies, links)
        Just m -> do
          let !body = memBody m
              !about = memAboutRefs m
              !bodies' = Map.insert i body bodies
              !links' = if Set.null about then links else Map.insert i about links
          pure (bodies', links')

-- Compare --------------------------------------------------------------

-- | One memory in a comparison: the memory and the refs that point at it now.
data CompareSide = CompareSide
  { sideId :: Id,
    sideMemory :: Memory,
    sideRefs :: [Name]
  }
  deriving (Eq, Show)

-- | Two memories, and what each one says that the other one lacks.
data CompareReport = CompareReport
  { crFirst :: CompareSide,
    crSecond :: CompareSide,
    crResult :: Comparison
  }
  deriving (Eq, Show)

-- | Read two memories and compare their text ('Akyuu.Compare.compareText').
--
-- It reads and checks both memories ('getMemory'), so a memory that GC
-- deleted gives 'Pruned' with the memories that replace it. It writes
-- nothing and does not sync the cache. The refs are the current values.
compareMemories :: Env -> Id -> Id -> IO (Either AkyuuError CompareReport)
compareMemories env a b = runExceptT $ do
  ma <- ExceptT (getMemory env a)
  mb <- ExceptT (getMemory env b)
  named <- ExceptT (listRefValues env)
  let held i = sort [n | (n, x) <- named, x == i]
  pure
    CompareReport
      { crFirst = CompareSide a ma (held a),
        crSecond = CompareSide b mb (held b),
        crResult = Compare.compareText (memBody ma) (memBody mb)
      }

-- Reviews --------------------------------------------------------------

-- | Record that two memories are different, and that both are true
-- ('Akyuu.Review.review'). @check@ then leaves the pair out.
--
-- Both memories must be in the store, like a pin: an id that nothing has is
-- most likely a typo. The agent is the name of who judged. The note can be
-- empty.
reviewPair :: Env -> Id -> Id -> Text -> Text -> IO (Either AkyuuError ())
reviewPair env a b agent note = runExceptT $ do
  _ <- either (throwE . fromBuild) pure (checkField "agent" agent)
  unless (a /= b) (throwE (BadInput "A memory cannot be different from itself. Give two ids."))
  forM_ [a, b] $ \i -> do
    there <- store (Store.exists (envStore env) i)
    unless there (missing env i)
  now <- liftIO getCurrentTime
  r <- liftIO (Review.review (envStore env) a b (Review agent now (T.strip note)))
  withExceptT (StoreFailed . StoreIO) (except r)

-- | Remove the review of a pair. A pair that is not reviewed is not an error.
unreviewPair :: Env -> Id -> Id -> IO (Either AkyuuError ())
unreviewPair env a b = runExceptT $ do
  r <- liftIO (Review.unreview (envStore env) a b)
  withExceptT (StoreFailed . StoreIO) (except r)

-- | Every reviewed pair, sorted.
listReviewed :: Env -> IO (Either AkyuuError [(Review.Pair, Review)])
listReviewed env = runExceptT $ do
  r <- liftIO (Review.listReviews (envStore env))
  withExceptT (StoreFailed . StoreIO) (except r)

-- Context --------------------------------------------------------------

-- | One ref of a tier, as @context@ shows it.
data ContextEntry
  = -- | The ref, the memory that it points at now, and the memory.
    Present Name Id Memory
  | -- | The store has no such ref. The first part says who asked for it.
    Absent RefOrigin Name
  | -- | The store has no manifest (the ref of the manifest does not exist).
    NoManifest Name
  deriving (Eq, Show)

-- | Why a ref is in the context.
data RefOrigin
  = -- | The manifest names it, in the tier or in an @at@ line. The caller may
    -- have asked for it too.
    FromManifest
  | -- | Only the caller asked for it.
    FromCaller
  deriving (Eq, Show)

-- | What a session reads at the start: the memories of a tier and of the
-- refs that the caller asked for, and the names of the other refs.
data ContextReport = ContextReport
  { ctxTier :: Text,
    ctxEntries :: [ContextEntry],
    -- | The refs that are in no entry. They tell an agent what else it can read.
    ctxOthers :: [Name]
  }
  deriving (Eq, Show)

-- | The context of a tier ('Akyuu.Tier').
--
-- The manifest is the memory that the first ref points at. The tier is a name
-- in it. The refs of the @at@ lines for the place come after the refs of the
-- tier, and the extra refs after them, and a ref that is in
-- both comes once. A ref that does not exist gives 'Absent': one stale name
-- must not hide the other memories. The other refs are listed by name and not
-- read, so a damaged one does not matter here. A manifest that is invalid,
-- and a tier that it does not have, are errors, with a text that says what
-- to do. It writes nothing and does not sync the cache.
contextFor :: Env -> Name -> Text -> Maybe Place -> [Name] -> IO (Either AkyuuError ContextReport)
contextFor env manifestRef tier place extra = runExceptT $ do
  mref <- lookupRef env manifestRef
  case mref of
    -- No manifest yet (a new store): the extra refs, and a hint.
    Nothing -> report [NoManifest manifestRef] [] (nubOrd extra) []
    Just ref -> do
      m <- ExceptT (getMemory env (current ref))
      manifest <- either (throwE . BadInput . describeTierError) pure (parseManifest (memBody m))
      let expanded = either (throwE . BadInput . describeExpandError) pure . expand manifest tier place
      named <- expanded []
      wanted <- expanded extra
      report [] named wanted [manifestRef]
  where
    report hints named wanted hidden = do
      entries <- forM wanted $ \n ->
        lookupRef env n >>= maybe (pure (Absent (if n `elem` named then FromManifest else FromCaller) n)) (\r -> Present n (current r) <$> ExceptT (getMemory env (current r)))
      names <- ExceptT (listRefNames env)
      pure ContextReport {ctxTier = tier, ctxEntries = hints <> entries, ctxOthers = filter (`notElem` (wanted <> hidden)) names}

-- Episodes -------------------------------------------------------------

-- | Append an episode to the log that the manifest names for a place
-- (@log@ lines, see "Akyuu.Tier"), and return the ref and the new 'Id'. If no
-- line contains the place, the error says how to add one.
noteEpisode :: Env -> Name -> Place -> NewMemory -> IO (Either AkyuuError (Name, Id))
noteEpisode env manifestRef place new = runExceptT $ do
  mref <- ExceptT (readRef env manifestRef)
  m <- ExceptT (getMemory env (current mref))
  manifest <- either (throwE . BadInput . describeTierError) pure (parseManifest (memBody m))
  logRef <- case placeLog place manifest of
    Just r -> pure r
    Nothing ->
      throwE . BadInput $
        "The manifest has no log line for this directory. Add a line such as 'log *: me/log' to the memory of the ref " <> Refs.nameText manifestRef <> "."
  i <- ExceptT (appendEpisode env logRef new)
  pure (logRef, i)

-- | Append an episode to the log that a ref names ('Akyuu.Episode.append').
-- A ref that does not exist starts a log. The new memory gets a @follows@
-- edge to the newest episode, and the ref moves to it.
--
-- The memory must not have a @follows@ edge: append adds it. It can have
-- @derived_from@ edges to its evidence, except that the first episode of a log
-- cannot have exactly one: an older log links its episodes with one
-- @derived_from@ edge, so a reader would take the evidence for the episode
-- before it ('Akyuu.Episode.previous').
appendEpisode :: Env -> Name -> NewMemory -> IO (Either AkyuuError Id)
appendEpisode env n nm = runExceptT $ do
  let count k = length [() | Edge k' _ <- Set.toList (newEdges nm), k' == k]
  unless (count Follows == 0) (throwE (BadInput "An episode links to the one before it with follows, and append adds that edge."))
  linkable env nm
  m <- buildNow nm
  i <- ExceptT $
    withRefMutation env $ \held -> runExceptT $ do
      there <- lookupRef env n
      when (there == Nothing && count DerivedFrom == 1) $
        throwE (BadInput "The first episode of a log cannot have exactly one derived_from edge: older logs link their episodes that way. Give it in the next episode, or use about or refines.")
      withExceptT fromSupersede (ExceptT (Episode.appendWith held (envStore env) (envRefs env) n m))
  liftIO (embedNew env i (newBody nm))
  pure i

-- | 'readLog' for the episodes of the last length of time only, newest
-- first, at most @limit@ of them. The first older episode is a continuation,
-- unless traversal was interrupted: filtering must not hide damage.
readLogSince :: Env -> Name -> Int -> NominalDiffTime -> IO (Either AkyuuError Walk)
readLogSince env n limit age = runExceptT $ do
  now <- liftIO getCurrentTime
  Episode.Walk es end <- ExceptT (readLog env n limit)
  let cutoff = addUTCTime (negate age) now
      (recent, older) = span (\(_, m) -> memCreated m >= cutoff) es
      filteredEnd = case (end, older) of
        (Episode.Interrupted _ _, _) -> end
        (_, (i, _) : _) -> Episode.Limited i
        _ -> end
  pure (Episode.Walk recent filteredEnd)

-- | Read a log, newest episode first, up to a limit of episodes.
-- A missing ref is an error; an unreadable episode is retained as an
-- interruption alongside the readable prefix.
readLog :: Env -> Name -> Int -> IO (Either AkyuuError Walk)
readLog env n limit = runExceptT $ do
  ref <- ExceptT (readRef env n)
  liftIO (Episode.walk (envStore env) limit (current ref))

-- Levels ---------------------------------------------------------------

-- | Every level of a log, from level 0 (the log), each one oldest first
-- ('Akyuu.Levels'). The list stops at the first level whose ref does not
-- exist. Every chain must be complete; unreadable episodes and ref errors
-- other than absence are errors.
readLevels :: Env -> Name -> IO (Either AkyuuError [Levels.Chain])
readLevels env n = runExceptT $ do
  ref0 <- ExceptT (readRef env n)
  base <- walkRef ref0
  rest <- above 1
  pure (base : rest)
  where
    walkRef ref = do
      w <- liftIO (Episode.walk (envStore env) maxBound (current ref))
      case Episode.walkEnd w of
        Episode.Complete -> pure (reverse (Episode.walkEntries w))
        Episode.Interrupted i e -> throwE (LogInterrupted i e)
        Episode.Limited _ -> throwE (BadInput "The log exceeds the traversal limit; its history is incomplete.")
    above :: Int -> ExceptT AkyuuError IO [Levels.Chain]
    above k = do
      r <- levelName n k
      there <- lookupRef env r
      case there of
        Nothing -> pure []
        Just ref -> (:) <$> walkRef ref <*> above (k + 1)

-- | The ref of a level of a log ('Akyuu.Levels.levelRef').
levelName :: Name -> Int -> ExceptT AkyuuError IO Name
levelName n k = either (throwE . BadName (Refs.nameText n)) pure (Levels.levelRef n k)

-- | Record a summary at a level of a log, and return its 'Id'. The sources
-- must be the oldest memories of the level below that no summary covers
-- ('Akyuu.Levels.checkSources'). The summary gets a @derived_from@ edge to
-- each source, and is appended to the log of its level, which starts with
-- the first summary.
--
-- Two agents that summarise the same stretch at the same time can both pass
-- the check. Then @check@ shows two summaries of one stretch.
summariseLog :: Env -> Name -> Int -> [Id] -> NewMemory -> IO (Either AkyuuError Id)
summariseLog env n k ids nm = runExceptT $ do
  levels <- ExceptT (readLevels env n)
  either (throwE . BadInput) pure (Levels.checkSources k ids levels)
  r <- levelName n k
  ExceptT (appendEpisode env r nm {newEdges = newEdges nm <> Set.fromList (map (Edge DerivedFrom) ids)})

-- | The sources of a summary (its @derived_from@ edges), newest first, in the
-- order of their chain ('Akyuu.Levels.chainOrder'). A memory with no sources
-- is an error: it is not a summary.
unfoldMemory :: Env -> Id -> IO (Either AkyuuError [(Id, Memory)])
unfoldMemory env i = runExceptT $ do
  m <- ExceptT (getMemory env i)
  case Levels.sources m of
    [] -> throwE (BadInput "This memory has no derived_from edges, so it is not a summary and has nothing to unfold.")
    ss -> do
      ms <- traverse (\s -> (,) s <$> ExceptT (getMemory env s)) ss
      pure (Levels.chainOrder ms)

-- Topics ---------------------------------------------------------------

-- | A topic as an agent reads it: the ref, the id of its current memory (the
-- source of its version, 'Akyuu.Topic.versionToken'), the memory, the refs
-- that the memory is about, and the topics whose current memory is about
-- this one.
data TopicView = TopicView
  { tvName :: Name,
    tvId :: Id,
    tvMemory :: Memory,
    tvAbout :: [Name],
    tvMentionedBy :: [Name]
  }
  deriving (Eq, Show)

-- | The new text of a topic, and the about-ref links of the new memory if
-- they change. The memory keeps its links when there are none here.
data Revision = Revision Text (Maybe (Set Name))

-- | The ref of a topic. A topic that does not exist is an error that names
-- the names that are near.
topicRef :: Env -> Name -> ExceptT AkyuuError IO Ref
topicRef env n = lookupRef env n >>= maybe (noTopic env n) pure

-- | The error for a topic that does not exist, with the names that are
-- near the one that was given.
noTopic :: Env -> Name -> ExceptT AkyuuError IO a
noTopic env n = do
  names <- either (const []) id <$> liftIO (listRefNames env)
  let near = Topic.suggestNames n names
  throwE . BadInput $
    "There is no topic '"
      <> Refs.nameText n
      <> "'."
      <> (if null near then "" else " Close names: " <> T.intercalate ", " (map Refs.nameText near) <> ".")
      <> " To make a topic, use remember."

-- | The refs that the @log@ lines of the manifest name. A manifest that
-- cannot be read names none: a topic verb then relies on the other marks of
-- a log ('Akyuu.Topic.isLogTopic').
topicLogs :: Env -> Name -> IO [Name]
topicLogs env manifestRef = either (const []) id <$> runExceptT go
  where
    go = do
      ref <- ExceptT (readRef env manifestRef)
      m <- ExceptT (getMemory env (current ref))
      pure (either (const []) logRefs (parseManifest (memBody m)))

-- | Read a topic: its text, its version, and its links.
recallTopic :: Env -> Name -> IO (Either AkyuuError TopicView)
recallTopic env n = runExceptT $ do
  ref <- topicRef env n
  let i = current ref
  m <- ExceptT (getMemory env i)
  heads <- ExceptT (listRefValues env)
  links <- ExceptT (aboutRefLinks env)
  let mentions = [h | (h, hi) <- heads, h /= n, Just ns <- [Map.lookup hi links], n `Set.member` ns]
  pure TopicView {tvName = n, tvId = i, tvMemory = m, tvAbout = Set.toAscList (memAboutRefs m), tvMentionedBy = mentions}

-- | The topics that are related to one topic, the best first
-- ('Akyuu.Related.relatedTo'). The names in the set are left out: the caller
-- shows them already.
--
-- This reads the current memory of every ref, the about-ref links from the
-- cache and, if an embedder is set, the vectors of those memories. Every
-- failure gives fewer inputs, not an error: a store without vectors gets the
-- list that links and mentions give, and a store that cannot be read gets an
-- empty list. The list is worked out on each call and is never written.
relatedTopics :: Env -> Name -> Related.Config -> Set Name -> Name -> IO [Related.Related]
relatedTopics env manifestRef cfg leaveOut self = either (const []) id <$> runExceptT go
  where
    go = do
      heads <- ExceptT (listRefValues env)
      logs <- liftIO (topicLogs env manifestRef)
      mems <- liftIO (forM heads (\(n, i) -> fmap (\m -> (n, i, m)) <$> getMemory env i))
      let held = [h | Right h@(n, _, m) <- mems, not (Topic.isLogTopic logs n m)]
          holders = Map.fromListWith (<>) [(i, Set.singleton n) | (n, i, _) <- held]
      aboutRefs <- ExceptT (aboutRefLinks env)
      graph <- either (const Nothing) Just <$> liftIO (Cache.loadGraph (envCache env))
      let -- The topics that an edge reaches: the target, or what replaced it.
          reached (Edge k t)
            | k `elem` [About, DerivedFrom, Graph.Refines] = Set.unions [Map.findWithDefault Set.empty c holders | c <- Set.toList (maybe (Set.singleton t) (Query.resolve t) graph)]
            | otherwise = Set.empty
          linksOf i m = Map.findWithDefault Set.empty i aboutRefs `Set.union` Set.unions (map reached (Set.toList (memEdges m)))
      vectors <- liftIO (chunkVectors env (map (\(_, i, _) -> i) held))
      let topics =
            [ Related.Topic n (Related.topicVector (Map.findWithDefault [] i vectors)) (linksOf i m) (memBody m)
            | (n, i, m) <- held
            ]
      pure (Related.relatedTo cfg (Related.similarityStats topics) leaveOut self topics)

-- | The vectors of the chunks of these memories, for the embedder that is set.
-- Without an embedder, or when the table cannot be read, there are none.
chunkVectors :: Env -> [Id] -> IO (Map.Map Id [Embed.Vector])
chunkVectors env ids = do
  loaded <- withConfiguredVectors env (\e vs -> Embed.loadVectors vs (Embed.embModel e))
  let wanted = Set.fromList ids
  pure $ case loaded of
    Just (_, Right stored) ->
      Map.fromListWith (<>) [(i, [v]) | (i, v) <- stored, i `Set.member` wanted]
    _ -> Map.empty

-- | Search, and show the hits as topics, at most this many.
--
-- A hit on an old version becomes the current memory of the same topic
-- ('Akyuu.Query.resolve'). Two hits on one memory become one entry. A memory
-- that no ref names, such as an episode that is not the newest of its log,
-- is an entry with no topic.
recallQuery :: Env -> Int -> Text -> IO (Either AkyuuError [Entry])
recallQuery env limit q = runExceptT $ do
  r <- ExceptT (searchMemories env Query.defaultSearchOptions {Query.searchLimit = limit, Query.searchHops = 0} q)
  graph <- either (const Nothing) Just <$> liftIO (Cache.loadGraph (envCache env))
  let currentOf m
        | Set.null (Query.matchSupersededBy m) = [Query.matchId m]
        | otherwise = maybe [] (Set.toAscList . Query.resolve (Query.matchId m)) graph
      ids = nubOrd (concatMap currentOf (Query.matches r))
  heads <- ExceptT (listRefValues env)
  entries <- forM (take limit ids) $ \i -> do
    m <- ExceptT (getMemory env i)
    pure $ case [n | (n, hi) <- heads, hi == i] of
      [] -> [Entry Nothing i m]
      ns -> map (\n -> Entry (Just n) i m) ns
  pure (take limit (concat entries))

-- | Make a new topic, and return the id of its memory and the topics whose
-- text is close to the new text ('Akyuu.Topic.closeTopics'). The close
-- topics are advice: the write has been made.
--
-- A topic that exists is refused, and the error shows how its text starts
-- and names the verbs that change it. The search for close topics reads the
-- current memory of every other ref, so it costs a read for each topic.
rememberTopic :: Env -> Name -> Text -> Text -> Text -> Set Name -> IO (Either AkyuuError (Id, [Name]))
rememberTopic env topic agent kind text about = runExceptT $ do
  there <- lookupRef env topic
  forM_ there $ \ref -> do
    m <- ExceptT (getMemory env (current ref))
    let (start, _) = Topic.cutText 100 (T.strip (T.takeWhile (/= '\n') (T.strip (memBody m))))
    throwE . BadInput $
      "The topic '"
        <> Refs.nameText topic
        <> "' exists. Its text starts: "
        <> start
        <> " Use add_to to add a line, revise to change a part, or replace to rewrite it."
  i <- ExceptT (addUnderRef env topic NewMemory {newKind = kind, newAgent = agent, newEdges = Set.empty, newBody = text, newAboutRefs = about})
  let mine = Check.shingles (Check.normalise text)
  liftIO (cacheShingles (envShingles env) i mine)
  heads <- ExceptT (listRefValues env)
  memo <- liftIO (readIORef (envShingles env))
  shingled <- liftIO . fmap catMaybes . forM [(n, hi) | (n, hi) <- heads, n /= topic] $ \(n, hi) ->
    case Map.lookup hi memo of
      Just ss -> pure (Just (n, ss))
      Nothing -> do
        r <- getMemory env hi
        case r of
          Left _ -> pure Nothing
          Right m -> do
            let ss = Check.shingles (Check.normalise (memBody m))
            cacheShingles (envShingles env) hi ss
            pure (Just (n, ss))
  -- Prune superseded/deleted heads so long MCP sessions never accumulate stale entries.
  let liveIds = Set.fromList (i : map snd heads)
  liftIO (atomicModifyIORef' (envShingles env) (\m -> (Map.restrictKeys m liveIds, ())))
  pure (i, Topic.closeTopicsByShingles mine shingled)

maxCachedShingles :: Int
maxCachedShingles = 512

cacheShingles :: IORef (Map.Map Id (Set Text)) -> Id -> Set Text -> IO ()
cacheShingles ref i ss =
  atomicModifyIORef' ref $ \m ->
    let m'
          | Map.member i m = m
          | Map.size m >= maxCachedShingles = Map.singleton i ss
          | otherwise = Map.insert i ss m
     in (m', ())

-- | Add a line to the end of a topic. The server reads the memory, adds the
-- text and moves the ref under one hold of the store lock ('supersedeBy'), so
-- the agent needs no version and never loses a race. A busy lock is tried
-- again ('retryLocked').
addToTopic :: Env -> Name -> Text -> Name -> Text -> IO (Either AkyuuError (Id, Memory))
addToTopic env manifestRef agent topic text
  | T.null (T.strip text) = pure (Left (BadInput "The text to add is empty."))
  | otherwise = rewriteTopic env manifestRef agent topic $ \_ old ->
      bimap (BadInput . Amend.describeAmend) (\b -> Revision b Nothing) (Amend.applyEdits [Amend.Append text] (memBody old))

-- | Change a part of a topic: each edit gives text that occurs once in the
-- memory, and its replacement ('Akyuu.Amend.applyEdits'). The edits apply to
-- the current memory, also if it is newer than the one that the agent read.
-- When an edit does not apply, the error shows the current text, so that the
-- agent can correct the edit in one more call.
reviseTopic :: Env -> Name -> Text -> Name -> [Amend.Edit] -> IO (Either AkyuuError (Id, Memory))
reviseTopic env manifestRef agent topic edits = rewriteTopic env manifestRef agent topic $ \_ old ->
  case Amend.applyEdits edits (memBody old) of
    Right body -> Right (Revision body Nothing)
    Left e -> Left (BadInput (Amend.describeAmend e <> "\nThe current text of the topic is:\n" <> memBody old))

-- | Rewrite the whole text of a topic. The version must be the one that
-- 'recallTopic' gave ('Akyuu.Topic.versionToken'). If the topic has changed,
-- the error gives the current version and text, and nothing is written.
-- A version that is no version of this topic, for example one that GC
-- deleted, counts as a change: the store is not asked about it.
-- With links, the new memory is about these refs. Without, it keeps the
-- links of the old one.
replaceTopic :: Env -> Name -> Text -> Name -> Text -> Text -> Maybe (Set Name) -> IO (Either AkyuuError (Id, Memory))
replaceTopic env manifestRef agent topic token text about = runExceptT $ do
  prefix <- either (throwE . BadInput) pure (Topic.tokenPrefix token)
  forM_ about $ \links ->
    linkable env NewMemory {newKind = "fact", newAgent = agent, newEdges = Set.empty, newBody = text, newAboutRefs = links}
  ExceptT . rewriteTopic env manifestRef agent topic $ \i old ->
    if not (prefix `T.isPrefixOf` Id.render i)
      then
        Left . BadInput $
          "The topic changed since you read it. Its version is now "
            <> Topic.versionToken i
            <> ". Its current text is:\n"
            <> memBody old
            <> "\nMerge your change into this text, and call replace again with that version."
      else Right (Revision text about)

-- | Change a topic through a function of its current memory. The function
-- sees the id and the memory that the ref names under the lock. The new
-- memory keeps the kind, the edges (except the old @supersedes@ edges) and,
-- unless the revision says otherwise, the about-ref links of the old one.
--
-- A log is refused: its newest memory must stay in its chain
-- ('Akyuu.Topic.isLogTopic'). The result is the id and the new memory.
rewriteTopic :: Env -> Name -> Text -> Name -> (Id -> Memory -> Either AkyuuError Revision) -> IO (Either AkyuuError (Id, Memory))
rewriteTopic env manifestRef agent topic change = runExceptT $ do
  logs <- liftIO (topicLogs env manifestRef)
  now <- liftIO getCurrentTime
  let step i old
        | Topic.isLogTopic logs topic old =
            Left (BadInput ("'" <> Refs.nameText topic <> "' is a log. A log keeps its chain of episodes. Use note to add to it."))
        | otherwise = do
            Revision body about <- change i old
            first fromBuild . buildMemory now $
              NewMemory
                { newKind = memKind old,
                  newAgent = agent,
                  newEdges = withoutSupersedes (memEdges old),
                  newBody = body,
                  newAboutRefs = fromMaybe (memAboutRefs old) about
                }
  r <- liftIO (retryLocked 5 (supersedeBy (envStore env) (envRefs env) topic step))
  case r of
    Right (i, new) -> do
      liftIO (embedNew env i (memBody new))
      pure (i, new)
    Left (ReviseRefused e) -> throwE e
    Left (ReviseFailed (SupersedeRef (Refs.NoSuchRef _))) -> noTopic env topic
    Left (ReviseFailed e) -> throwE (fromSupersede e)

-- | Run an operation again, with a short wait, when the store lock was busy.
-- It stops after this many attempts. Any other result ends it at once.
retryLocked :: Int -> IO (Either (ReviseError e) a) -> IO (Either (ReviseError e) a)
retryLocked n act = do
  r <- act
  case r of
    Left (ReviseFailed (SupersedeRef Refs.Locked)) | n > 1 -> threadDelay 50000 >> retryLocked (n - 1) act
    _ -> pure r

-- The refs of the policy and the manifest ------------------------------------

-- | The ref of the policy from an option, else from a loaded config.
policyRefOf :: Config.Config -> Maybe Name -> Either AkyuuError Name
policyRefOf = refFromLoadedConfig Config.cfgPolicyRef

-- | The ref of the manifest of the tiers from an option, else from a loaded config.
tiersRefOf :: Config.Config -> Maybe Name -> Either AkyuuError Name
tiersRefOf = refFromLoadedConfig Config.cfgTiersRef

refFromLoadedConfig :: (Config.Config -> Config.Sourced Text) -> Config.Config -> Maybe Name -> Either AkyuuError Name
refFromLoadedConfig _ _ (Just n) = Right n
refFromLoadedConfig get c Nothing = let t = Config.sValue (get c) in first (BadName t) (Refs.mkName t)
