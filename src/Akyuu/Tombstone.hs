-- | Tombstones and trash: records of objects that GC moved or deleted.
--
-- Layout, under the root directory of the store:
--
-- > trash/sha256-9f3a….md      an object that phase 1 of GC moved
-- > tombstones/sha256-9f3a…    one file for each object that phase 2 deleted
module Akyuu.Tombstone
  ( -- * Tombstones
    Tombstone (..),
    TombstoneParseError (..),
    TombstoneError (..),
    renderTombstone,
    parseTombstone,
    tombstonePath,
    writeTombstone,
    lookupTombstone,
    listTombstones,

    -- * Trash
    trashId,
    listTrash,
  )
where

import Akyuu.Fs (atomicWrite, ifMissing, tryWith)
import Akyuu.Id (Id)
import Akyuu.Id qualified as Id
import Akyuu.Memory (timeFormat)
import Akyuu.Store (Store, storeRoot, trashPath)
import Control.Exception (IOException)
import Control.Monad.Trans.Except (ExceptT (ExceptT), runExceptT)
import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Maybe (catMaybes, fromMaybe, mapMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime, defaultTimeLocale, formatTime, parseTimeM)
import System.Directory (createDirectoryIfMissing, getModificationTime, listDirectory)
import System.FilePath ((</>))

-- | A record that GC deleted an object. A dangling link uses it to say
-- "pruned" and not "missing" (which would mean a damaged store).
--
-- The file is @tombstones/sha256-…@, with one line of UTF-8 text:
--
-- > pruned: 2026-10-10T12:00:00Z
--
-- The time is when phase 2 of sweep deleted the object, in UTC, in whole
-- seconds. A tombstone means only "GC deleted this once". An agent can add
-- the same object again later, so check the store first.
newtype Tombstone = Tombstone
  { -- | When GC deleted the object.
    prunedAt :: UTCTime
  }
  deriving (Eq, Show)

-- | Why some bytes are not a valid tombstone.
data TombstoneParseError
  = -- | The bytes are not UTF-8 text.
    TombstoneNotUtf8
  | -- | The text is not @pruned: \<time\>@. The error holds the text.
    BadTombstone Text
  deriving (Eq, Show)

-- | Why reading tombstones or trash failed.
data TombstoneError
  = -- | The disk gave an error.
    TombstoneIO IOException
  | -- | The tombstone of this 'Id' is not a valid tombstone.
    TombstoneCorrupt Id TombstoneParseError
  deriving (Eq, Show)

-- | Write a tombstone as bytes: @pruned: \<time\>@ and a newline. The time
-- keeps whole seconds only.
renderTombstone :: Tombstone -> ByteString
renderTombstone (Tombstone t) =
  TE.encodeUtf8 ("pruned: " <> T.pack (formatTime defaultTimeLocale timeFormat t) <> "\n")

-- | Read a tombstone from bytes. This reverses 'renderTombstone', for a time
-- in whole seconds. The final newline can be missing.
--
-- Like the @created@ header, the time must be in exactly the form that
-- 'renderTombstone' writes.
parseTombstone :: ByteString -> Either TombstoneParseError Tombstone
parseTombstone bs = do
  t <- first (const TombstoneNotUtf8) (TE.decodeUtf8' bs)
  let line = fromMaybe t (T.stripSuffix "\n" t)
      bad = Left (BadTombstone t)
  case T.stripPrefix "pruned: " line of
    Nothing -> bad
    Just v -> case parseTimeM False defaultTimeLocale timeFormat (T.unpack v) of
      Just u | formatTime defaultTimeLocale timeFormat u == T.unpack v -> Right (Tombstone u)
      _ -> bad

-- | The directory of the tombstones: @\<root\>/tombstones@.
tombstonesDir :: Store -> FilePath
tombstonesDir s = storeRoot s </> "tombstones"

-- | The file of a tombstone: @\<root\>/tombstones/sha256-…@.
--
-- This function is pure: it does not look at the disk.
tombstonePath :: Store -> Id -> FilePath
tombstonePath s i = tombstonesDir s </> T.unpack (Id.render i)

-- | Write a tombstone. A tombstone that is already there is replaced. This
-- function throws an 'IOException' on failure.
writeTombstone :: Store -> Id -> Tombstone -> IO ()
writeTombstone s i t = do
  createDirectoryIfMissing True (tombstonesDir s)
  atomicWrite (tombstonePath s i) (renderTombstone t)

-- | Read the tombstone of an object. Returns 'Nothing' if there is none.
-- Returns 'TombstoneCorrupt' if the file is not a valid tombstone.
lookupTombstone :: Store -> Id -> IO (Either TombstoneError (Maybe Tombstone))
lookupTombstone s i = do
  r <- tryWith TombstoneIO $ ifMissing Nothing (Just <$> BS.readFile (tombstonePath s i))
  pure $ r >>= traverse (first (TombstoneCorrupt i) . parseTombstone)

-- | All the tombstones, sorted by 'Id'. If there is no @tombstones@
-- directory, there are none. The function skips each name that is not an
-- 'Id', for example a temporary file of 'atomicWrite'.
--
-- A tombstone that is not valid is an error for the whole list
-- ('TombstoneCorrupt'), like a damaged ref in a list of refs. A person then
-- sees that something is wrong, and not only a shorter list.
listTombstones :: Store -> IO (Either TombstoneError [(Id, Tombstone)])
listTombstones s = do
  names <- tryWith TombstoneIO $ ifMissing [] (listDirectory (tombstonesDir s))
  case names of
    Left e -> pure (Left e)
    Right ns -> runExceptT $ do
      let ids = Set.toAscList (Set.fromList (mapMaybe (either (const Nothing) Just . Id.parse . T.pack) ns))
      catMaybes <$> traverse (\i -> fmap ((,) i) <$> ExceptT (lookupTombstone s i)) ids

-- | Read an 'Id' from the name of a file in @trash@: the text form and
-- @.md@. Other names (for example a file that a person put there) are
-- skipped.
trashId :: FilePath -> Maybe Id
trashId n = do
  stem <- T.stripSuffix ".md" (T.pack n)
  either (const Nothing) Just (Id.parse stem)

-- | The objects in @trash@, sorted by 'Id', each with the time that phase 1
-- of sweep moved it there (the file time).
--
-- If there is no @trash@ directory, the list is empty. A name that is not an
-- object is skipped. A file that phase 2 deletes during the call is skipped.
listTrash :: Store -> IO (Either TombstoneError [(Id, UTCTime)])
listTrash s = tryWith TombstoneIO $ do
  names <- ifMissing [] (listDirectory (storeRoot s </> "trash"))
  let ids = Set.toAscList (Set.fromList (mapMaybe trashId names))
  catMaybes <$> traverse (\i -> ifMissing Nothing (Just . (i,) <$> getModificationTime (trashPath s i))) ids
