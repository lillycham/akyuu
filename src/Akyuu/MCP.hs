{-# OPTIONS_GHC -Wno-missing-import-lists #-}

-- | A Model Context Protocol (MCP) server over stdio or HTTP.
--
-- The messages are JSON-RPC 2.0. The server has tools only: no resources, no
-- prompts, no sampling. A server offers the tools of one 'ToolSet'.
--
-- This module gathers the parts for a caller. The code is in:
--
-- * "Akyuu.MCP.Config": the settings.
-- * "Akyuu.MCP.Tool", "Akyuu.MCP.Args": what a tool is, and how it reads its
--   arguments.
-- * "Akyuu.MCP.Call", "Akyuu.MCP.Tools", "Akyuu.MCP.Run": the ordinary,
--   maintenance and topic tools.
-- * "Akyuu.MCP.Replica": the replicated tools.
-- * "Akyuu.MCP.Protocol": the messages.
-- * "Akyuu.MCP.Stdio", "Akyuu.MCP.Http": the transports.
module Akyuu.MCP
  ( -- * Tools
    ToolCall (..),
    Draft (..),
    LogArgs (..),
    logArgs,
    ContextArgs (..),
    noContextArgs,
    ReviewArgs (..),
    RememberArgs (..),
    ReplaceArgs (..),
    ToolResult (..),
    ReplicaCall (..),
    CallError (..),
    Tool (..),
    McpTool (..),
    ToolSet (..),
    toolsFor,
    toolsForConfig,
    parseToolCallFor,
    runTool,
    runReplicaTool,

    -- * Protocol
    McpConfig (..),
    Transport (..),
    defaultMcpConfig,
    supportedVersions,
    httpSupportedVersions,
    sessionConfig,
    handleMessage,
    decodeLine,
    parseErrorAnswer,
    answerValue,
    maxRequestLine,
    -- The reader of serve uses it; the tests call it on its own.
    firstLine,
    readLinesFrom,
    clientAgentValue,
    logLine,
    serve,
    serveReplica,
  )
where

import Akyuu.MCP.Args (CallError (..), Draft (..))
import Akyuu.MCP.Call (ContextArgs (..), LogArgs (..), RememberArgs (..), ReplaceArgs (..), ReviewArgs (..), ToolCall (..), logArgs, noContextArgs)
import Akyuu.MCP.Config (McpConfig (..), ToolSet (..), Transport (..), defaultMcpConfig)
import Akyuu.MCP.Protocol (McpTool (..), answerValue, clientAgentValue, decodeLine, handleMessage, httpSupportedVersions, logLine, maxRequestLine, parseErrorAnswer, parseToolCallFor, sessionConfig, supportedVersions, toolsFor, toolsForConfig)
import Akyuu.MCP.Replica (runReplicaTool)
import Akyuu.MCP.Run (runTool)
import Akyuu.MCP.Stdio (firstLine, readLinesFrom, serve, serveReplica)
import Akyuu.MCP.Tool (Tool (..), ToolResult (..))
import Akyuu.Sync.Api (ReplicaCall (..))
