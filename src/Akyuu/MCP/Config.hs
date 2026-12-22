-- | The settings of the MCP server.
module Akyuu.MCP.Config
  ( ToolSet (..),
    Transport (..),
    McpConfig (..),
    defaultMcpConfig,
    overHttp,
    sessionCwd,
    defaultAuthor,
    isAbsoluteOrTilde,
  )
where

import Akyuu.Related qualified as Related
import Akyuu.Source qualified as Source
import Akyuu.Tier (defaultPolicyRef, defaultTiersRef)
import Data.Text (Text)
import Data.Text qualified as T

-- | Ordinary writers use retained creation and version-checked revisions.
-- Maintenance exposes the full interface, with the same version checks.
-- Topic speaks in topics and plain text: no ids, no edge kinds, and a version
-- only where a whole text is rewritten.
data ToolSet = Ordinary | Maintenance | Topic | Replicated
  deriving (Eq, Show)

-- | How the server reaches its clients, and with it where a session works.
data Transport
  = -- | One client on stdin and stdout. The directory is where the server runs,
    -- which stands for where the session works, if it is known.
    Stdio (Maybe Text)
  | -- | Many clients over HTTP. The server cannot know the directory of a
    -- session, so each caller gives @cwd@.
    Http
  deriving (Eq, Show)

-- | What the server tells a client about this store.
data McpConfig = McpConfig
  { -- | The name of the ref that holds the policy for this store: how the
    -- store is used for memory. The instructions of the server name it, so a
    -- client reads it first. The server does not check that the ref exists.
    mcpPolicyRef :: Text,
    -- | The name of the ref of the manifest of the tiers. The tool @context@
    -- reads it. See "Akyuu.Tier".
    mcpTiersRef :: Text,
    -- | The default author for notes and ordinary writes. Empty: take the name that the
    -- client gives in @initialize@ (@clientInfo.name@, for example
    -- @claude-code@), or else @agent@.
    mcpAgent :: Text,
    -- | The home directory of the server, used to expand @~@-prefixed rules in
    -- the tier manifest even when the server knows no directory.
    mcpHome :: Text,
    mcpTransport :: Transport,
    mcpToolSet :: ToolSet,
    -- | Show the topics that are related to a topic when it is recalled
    -- ("Akyuu.Related"). 'Nothing': do not.
    mcpRelated :: Maybe Related.Config,
    -- | Offer the tool @source_show@ ("Akyuu.Source"), with these roots to
    -- find sessions under. 'Nothing': do not offer it. It is off unless the
    -- person sets @[source] mcp = true@, because it hands text from the
    -- transcripts of one agent to another.
    mcpSource :: Maybe [Source.Root],
    -- | The root of the store. The server looks for the file @disabled@ in it
    -- (see "Akyuu.Disabled"), for each call of a tool. 'Nothing': only the
    -- variable @AKYUU_DISABLED@ turns the tools off.
    mcpRoot :: Maybe FilePath
  }
  deriving (Eq, Show)

-- | The policy ref is @policy/memory@. This is a plain name, not the name of
-- one agent. A store that uses another name sets it with @--policy-ref@ or
-- @AKYUU_POLICY_REF@.
defaultMcpConfig :: McpConfig
defaultMcpConfig =
  McpConfig
    { mcpPolicyRef = defaultPolicyRef,
      mcpTiersRef = defaultTiersRef,
      mcpAgent = "agent",
      mcpHome = "",
      mcpTransport = Stdio Nothing,
      mcpToolSet = Ordinary,
      mcpRelated = Nothing,
      mcpSource = Nothing,
      mcpRoot = Nothing
    }

-- | Does the server serve HTTP? Then a tool that reads @cwd@ needs it whole.
overHttp :: McpConfig -> Bool
overHttp cfg = mcpTransport cfg == Http

-- | The directory of a session that gives none.
sessionCwd :: McpConfig -> Maybe Text
sessionCwd cfg = case mcpTransport cfg of
  Stdio dir -> dir
  Http -> Nothing

-- | The default author of a write: the name that the server was given.
defaultAuthor :: McpConfig -> Text
defaultAuthor cfg = if T.null (mcpAgent cfg) then "agent" else mcpAgent cfg

-- | Whether a directory path is absolute or starts with @~@.
isAbsoluteOrTilde :: Text -> Bool
isAbsoluteOrTilde d = "/" `T.isPrefixOf` d || d == "~" || "~/" `T.isPrefixOf` d
