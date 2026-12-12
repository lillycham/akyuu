-- | Pins: markers that keep a memory (and what it retains) alive during GC.
--
-- Layout, under the root directory of the store:
--
-- > pins/sha256-9f3a…          one empty file for each pin
--
-- Pinning and unpinning take the shared store mutation lock. Listing pins
-- reads the directory without locking and skips any temporary files.
module Akyuu.Pins
  ( PinError (..),
    pinPath,
    pin,
    pinWith,
    unpin,
    listPins,
  )
where

import Akyuu.Fs (atomicWrite, ifMissing, tryWith)
import Akyuu.Id (Id)
import Akyuu.Id qualified as Id
import Akyuu.Mutation (Mutation, checkMutation, withMutation)
import Akyuu.Store (Store, storeRoot)
import Control.Exception (IOException)
import Data.ByteString qualified as BS
import Data.Maybe (mapMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text qualified as T
import System.Directory (createDirectoryIfMissing, listDirectory, removeFile)
import System.FilePath ((</>))

-- | Why a pin operation failed.
data PinError
  = -- | The disk gave an error.
    PinIO IOException
  | -- | Another mutation or GC run held the store lock.
    PinLocked
  deriving (Eq, Show)

-- | The directory of the pins: @\<root\>/pins@.
pinsDir :: Store -> FilePath
pinsDir s = storeRoot s </> "pins"

-- | The file of a pin: @\<root\>/pins/sha256-…@. The file is empty. Its name
-- is the pin.
--
-- This function is pure: it does not look at the disk.
pinPath :: Store -> Id -> FilePath
pinPath s i = pinsDir s </> T.unpack (Id.render i)

-- | Pin an object, so that GC keeps it and what it retains. Pinning an object
-- twice is the same as once. The object does not have to be in the store.
pin :: Store -> Id -> IO (Either PinError ())
pin s i = withMutation (storeRoot s) PinLocked PinIO $ \held -> pinWith held s i

-- | Pin under the mutation lock of a compound operation.
pinWith :: Mutation -> Store -> Id -> IO (Either PinError ())
pinWith held s i = tryWith PinIO $ do
  checkMutation held (storeRoot s)
  createDirectoryIfMissing True (pinsDir s)
  atomicWrite (pinPath s i) BS.empty

-- | Remove a pin. If the object is not pinned, the function does nothing.
unpin :: Store -> Id -> IO (Either PinError ())
unpin s i = withMutation (storeRoot s) PinLocked PinIO $ \_ ->
  tryWith PinIO $ ifMissing () (removeFile (pinPath s i))

-- | All the pins. If there is no @pins@ directory, there are no pins. The
-- function skips each name that is not an 'Id', for example a temporary
-- file of 'atomicWrite'.
listPins :: Store -> IO (Either PinError (Set Id))
listPins s = tryWith PinIO $ do
  names <- ifMissing [] (listDirectory (pinsDir s))
  pure $ Set.fromList $ mapMaybe (either (const Nothing) Just . Id.parse . T.pack) names
