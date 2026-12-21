-- | Current store graph snapshots: the cached graph extended with any objects
-- in the store that the cache has not indexed yet, plus optional file ages.
--
-- Everything here is read-only: it writes neither the store nor the cache.
--
-- A file that is not a valid memory stops the functions for GC ('extendGraph',
-- 'snapshot'): GC must not guess at edges that it cannot read. The functions
-- for a view ('viewGraph', 'viewSnapshot') leave the memory out, as a search
-- does ('Akyuu.Cache.sync'), and 'Akyuu.Ops.verifyStore' reports the file.
module Akyuu.Snapshot
  ( SnapshotError (..),
    timesOf,
    extendGraph,
    extendGraphWith,
    snapshot,
    viewGraph,
    viewSnapshot,
  )
where

import Akyuu.Cache (Cache, CacheError)
import Akyuu.Cache qualified as Cache
import Akyuu.Fs (ifMissing, tryWith)
import Akyuu.Graph (Graph, nodes, singleton)
import Akyuu.Id (Id)
import Akyuu.Memory (Memory (memEdges))
import Akyuu.Store (Store, StoreError (BadMemory, NotFound), objectPath)
import Akyuu.Store qualified as Store
import Control.Exception (IOException)
import Control.Monad.Trans.Except (ExceptT (ExceptT), runExceptT, withExceptT)
import Data.Foldable (toList)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes)
import Data.Set qualified as Set
import Data.Time (UTCTime)
import System.Directory (getModificationTime)

-- | Why reading a graph snapshot failed.
data SnapshotError
  = -- | The disk gave an error.
    SnapshotIO IOException
  | -- | A store function failed.
    SnapshotStore StoreError
  | -- | A cache function failed.
    SnapshotCache CacheError
  deriving (Eq, Show)

-- | When each of these objects came into the store: the modification time
-- of its file.
--
-- GC uses the file time, not the @created@ header of the memory. An agent
-- writes @created@, and it can be old (an import) or wrong (a bad clock).
-- The file time says when the object came to /this/ store, and the grace
-- period is about that.
--
-- An object that is gone between 'Akyuu.Store.list' and the read is left
-- out, so it counts as young.
timesOf :: (Foldable f) => Store -> f Id -> IO (Either SnapshotError (Map Id UTCTime))
timesOf s ids = tryWith SnapshotIO $ Map.fromList . catMaybes <$> traverse age (toList ids)
  where
    age i = ifMissing Nothing (Just . (i,) <$> getModificationTime (objectPath s i))

-- | Add to a graph each object of the store that is not a node of it yet.
--
-- The function lists the store and reads only the new objects, so it is
-- cheap when few objects are new. An object that is gone before the read is
-- skipped. Any other store error stops it.
extendGraph :: Store -> Graph -> IO (Either SnapshotError Graph)
extendGraph s g = runExceptT $ do
  ids <- withExceptT SnapshotStore (ExceptT (Store.list s))
  ExceptT (extendGraphWith s ids g)

-- | Like 'extendGraph', reusing an object listing the caller already read.
extendGraphWith :: Store -> [Id] -> Graph -> IO (Either SnapshotError Graph)
extendGraphWith = extendUnless (const False)

-- | 'extendGraphWith', leaving out the objects with these errors.
extendUnless :: (StoreError -> Bool) -> Store -> [Id] -> Graph -> IO (Either SnapshotError Graph)
extendUnless skipped s ids g = runExceptT $ do
  new <- catMaybes <$> traverse (ExceptT . fetch) (filter (`Set.notMember` nodes g) ids)
  pure (g <> foldMap (\(i, m) -> singleton i (Set.toList (memEdges m))) new)
  where
    fetch i = do
      r <- Store.get s i
      pure $ case r of
        Left (NotFound _) -> Right Nothing
        Left e | skipped e -> Right Nothing
        Left e -> Left (SnapshotStore e)
        Right m -> Right (Just (i, m))

-- | Read the graph for a view, without the file ages.
viewGraph :: Cache -> Store -> IO (Either SnapshotError Graph)
viewGraph c s = fmap fst <$> viewListed c s

-- | Read the graph for a view, and the file ages of all objects in the store.
viewSnapshot :: Cache -> Store -> IO (Either SnapshotError (Graph, Map Id UTCTime))
viewSnapshot c s = runExceptT $ do
  (g, ids) <- ExceptT (viewListed c s)
  (,) g <$> ExceptT (timesOf s ids)

viewListed :: Cache -> Store -> IO (Either SnapshotError (Graph, [Id]))
viewListed c s = runExceptT $ do
  cached <- withExceptT SnapshotCache (ExceptT (Cache.loadGraph c))
  ids <- withExceptT SnapshotStore (ExceptT (Store.list s))
  g <- ExceptT (extendUnless unreadable s ids cached)
  pure (g, ids)
  where
    unreadable e = case e of
      BadMemory _ _ -> True
      _ -> False

-- | Read the graph and the file ages of all objects in the store. This
-- function writes nothing: not the store, and not the cache.
snapshot :: Cache -> Store -> IO (Either SnapshotError (Graph, Map Id UTCTime))
snapshot c s = runExceptT $ do
  cached <- withExceptT SnapshotCache (ExceptT (Cache.loadGraph c))
  ids <- withExceptT SnapshotStore (ExceptT (Store.list s))
  g <- ExceptT (extendGraphWith s ids cached)
  ages <- ExceptT (timesOf s ids)
  pure (g, ages)
