-- | A new memory as a writer gives it, before it has a time of creation.
--
-- Both cores build their memories here: the legacy operations
-- ("Akyuu.Ops") and the replica ("Akyuu.Sync.Topics", "Akyuu.Sync.Logs").
-- The module has its own error type, so that the replica does not need the
-- error type of the legacy layer. This module is pure.
module Akyuu.NewMemory
  ( NewMemory (..),
    BuildError (..),
    describeBuildError,
    checkField,
    buildMemory,
  )
where

import Akyuu.Graph (Edge)
import Akyuu.Memory (Memory, MemoryError (InvalidField), mkMemory, validField, withAboutRefs)
import Akyuu.Refs (Name)
import Data.Bifunctor (first)
import Data.Set (Set)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime)

-- | What a person or an agent gives for a new memory. The time of creation
-- is not here: 'buildMemory' gets it.
data NewMemory = NewMemory
  { newKind :: Text,
    newAgent :: Text,
    newEdges :: Set Edge,
    newBody :: Text,
    -- | The refs that the memory is about (@about-ref@ headers). Each one
    -- must exist when the memory is written.
    newAboutRefs :: Set Name
  }
  deriving (Eq, Show)

-- | Why a 'NewMemory' cannot become a 'Memory'.
data BuildError
  = -- | The body has no text that is not white space.
    BlankBody
  | -- | A header value is not valid. The fields are the name of the header
    -- and the value.
    BadHeader Text Text
  deriving (Eq, Show)

-- | The text of a 'BuildError', for a person. "Akyuu.Error" shows the same
-- text for the same problem.
describeBuildError :: BuildError -> Text
describeBuildError BlankBody = "The body is empty. A memory needs some text. To forget a topic, say what should replace it."
describeBuildError (BadHeader name v) =
  "The "
    <> name
    <> " '"
    <> v
    <> "' is not valid. It must be one line of text, not empty, with no space at either end."

-- | Check a value for the @kind@ or @agent@ header. The first argument is
-- the name of the header, for the error.
--
-- The value must not be empty, must have one line, and must have no white
-- space at either end. 'Akyuu.Memory.renderMemory' needs this, and does not
-- check it. A line feed in a kind would write a second header line.
checkField :: Text -> Text -> Either BuildError Text
checkField header v
  | validField v = Right v
  | otherwise = Left (BadHeader header v)

-- | Make a memory, created at this time.
--
-- The time is cut to whole seconds, because 'Akyuu.Memory.renderMemory'
-- keeps whole seconds only. The memory then equals what the store reads
-- back.
--
-- The body must have some text that is not white space. Every writer builds
-- its memory here, so every writer refuses a blank body. A blank memory
-- that replaced a topic would erase it with no warning.
buildMemory :: UTCTime -> NewMemory -> Either BuildError Memory
buildMemory t n
  | T.null (T.strip (newBody n)) = Left BlankBody
  | otherwise =
      withAboutRefs (newAboutRefs n) <$> first (\(InvalidField h v) -> BadHeader h v) (mkMemory (newKind n) t (newAgent n) (newEdges n) (newBody n))
