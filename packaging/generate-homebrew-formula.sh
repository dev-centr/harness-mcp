#!/usr/bin/env bash
set -euo pipefail

VERSION="${1:?version required}"
MAC_ARM_SHA="${2:?macos-arm64 sha256 required}"
LIN_X64_SHA="${3:?linux-x64 sha256 required}"

cat <<EOF
class HarnessMcp < Formula
  desc "Remote Stateless Streamable HTTP MCP door for files, CLI/shell jobs, and agent rules"
  homepage "https://github.com/dev-centr/harness-mcp"
  version "${VERSION}"
  license "BSL-1.0"

  on_macos do
    on_arm do
      url "https://github.com/dev-centr/harness-mcp/releases/download/v${VERSION}/harness-mcp-${VERSION}-macos-arm64.tar.gz"
      sha256 "${MAC_ARM_SHA}"
    end
  end

  on_linux do
    on_intel do
      url "https://github.com/dev-centr/harness-mcp/releases/download/v${VERSION}/harness-mcp-${VERSION}-linux-x64.tar.gz"
      sha256 "${LIN_X64_SHA}"
    end
  end

  def install
    bin.install "harness-mcp"
  end

  test do
    assert_match "harness-mcp", shell_output("#{bin}/harness-mcp help")
  end
end
EOF
