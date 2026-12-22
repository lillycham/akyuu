-- | What a tool is. Each tool is one 'Tool' value: its name, its description,
-- its input schema, and the parser of its arguments. @tools/list@, the check of
-- the argument names and the parser all read that one value, so they cannot
-- disagree.
module Akyuu.MCP.Tool
  ( Tool (..),
    toolValue,
    checkArgNames,
    ToolResult (..),
    textResult,
  )
where

import Akyuu.Fuzzy qualified as Fuzzy
import Akyuu.MCP.Args (Args, CallError (BadArguments), objectSchema)
import Data.Aeson (Value, object, (.=))
import Data.Aeson.Key qualified as K
import Data.Aeson.KeyMap qualified as KM
import Data.List (sort, sortOn)
import Data.Text (Text)
import Data.Text qualified as T

-- | One tool: what @tools/list@ shows of it, and the parser of its
-- arguments to a call of type @c@.
data Tool c = Tool
  { toolName :: Text,
    toolDescription :: Text,
    -- | The properties of the input schema. Their names are the only
    -- arguments that a call can give.
    toolProps :: [(Text, Value)],
    -- | The names of the arguments that a call must give.
    toolRequired :: [Text],
    -- | Read the arguments. The names are checked before.
    toolParse :: Args -> Either CallError c
  }

-- | A tool as @tools/list@ shows it: name, description and input schema.
toolValue :: Tool c -> Value
toolValue t = object ["name" .= toolName t, "description" .= toolDescription t, "inputSchema" .= objectSchema (toolProps t) (toolRequired t)]

-- | Refuse an argument that the schema of the tool does not have. The schemas
-- say @additionalProperties: false@, and an argument that was dropped in
-- silence could change what a call means: an agent that sends @expect@ in
-- place of @expected@ would lose the check of the ref. The error names the
-- nearest argument, if one is near, and all of them.
checkArgNames :: Tool c -> Args -> Either CallError ()
checkArgNames t args = case filter (`notElem` known) (map K.toText (KM.keys args)) of
  [] -> Right ()
  (bad : _) ->
    Left . BadArguments $
      "The tool "
        <> toolName t
        <> " has no argument '"
        <> bad
        <> "'"
        <> maybe "" (\s -> " (did you mean '" <> s <> "'?)") (nearest bad)
        <> ". Its arguments are: "
        <> T.intercalate ", " known
        <> "."
  where
    known = sort (map fst (toolProps t))
    nearest w = case sortOn fst [(Fuzzy.editDistance w k, k) | k <- known] of
      ((d, k) : _) | d <= 2 -> Just k
      _ -> Nothing

-- | The result of a tool: text, whether it is an error, and the same answer
-- as JSON for @structuredContent@ (only the replicated tools give it).
data ToolResult = ToolResult
  { resultText :: Text,
    resultIsError :: Bool,
    resultStructured :: Maybe Value
  }
  deriving (Eq, Show)

-- | A result with text only.
textResult :: Text -> Bool -> ToolResult
textResult t e = ToolResult t e Nothing
