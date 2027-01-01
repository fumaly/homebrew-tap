# Harmus formula for the fumaly tap.
#
# This file is maintained by scripts/update-formula.sh: it reads the upstream
# release, verifies every referenced archive against the published SHA256SUMS,
# and rewrites the `version` and `url`/`sha256` lines below. See README.md.
#
# The archive is prebuilt and self-contained: nothing is compiled on the
# user's machine, and no Node, Bun, or Rust toolchain is needed at runtime
# (the Bun runtime is bundled under lib/ inside the archive).
#
# Note on versions: the release tag can trail the product version. The v1.0
# release ships archives named harmus-v1.0.0-*.tar.gz and the binaries report
# 1.0.0, so the formula keeps an explicit version line while the download path
# contains the v1.0 tag. When the tag and archive version match, the version
# line is omitted and Homebrew scans it from the URL. The update script derives
# the version from the published archive names, never from the tag alone.
class Harmus < Formula
  desc "Terminal coding agent with a Rust engine, OpenTUI, and TypeScript CLI"
  homepage "https://github.com/fumaly/harmus"
  license "MIT"

  on_macos do
    # Upstream publishes no macOS x86-64 archive: Intel Macs are deliberately
    # unsupported rather than pointed at a target that does not exist.
    if Hardware::CPU.arm?
      url "https://github.com/fumaly/harmus/releases/download/v1.1.1/harmus-v1.1.1-macos-arm64.tar.gz"
      sha256 "31533d38d3f77ee39d716876315ab019691643b0eed5b1b2e8b3237b700100ec"
    end
  end

  on_linux do
    if Hardware::CPU.intel?
      url "https://github.com/fumaly/harmus/releases/download/v1.1.1/harmus-v1.1.1-linux-x64.tar.gz"
      sha256 "5d69a1a9ac456b60de98ea79e00716df02b9724a90fdff9972a3424792facaff"
    else
      url "https://github.com/fumaly/harmus/releases/download/v1.1.1/harmus-v1.1.1-linux-arm64.tar.gz"
      sha256 "ae3999bd99a9126990844720f75ce2a59ea1a308a18114a2ea74c4ec8c2e0e30"
    end
  end

  def install
    # The launcher finds the bundled runtime and CLI next to its own real path
    # (bin/ and lib/ are siblings in the archive), so the tree is kept intact
    # inside libexec. bin holds wrappers that exec the real binaries rather
    # than symlinks to them: the launcher reads its path without resolving
    # symlinks on macOS, which would point it at the Homebrew prefix instead.
    libexec.install Dir["*"]

    %w[harmus harmus-core harmus-tui].each do |name|
      bin.write_exec_script libexec/"bin/#{name}"
    end

    # Completions and license notices: the originals stay in the libexec tree
    # and are linked into Homebrew's standard directories.
    bash_completion.install_symlink libexec/"share/completions/harmus.bash"
    zsh_completion.install_symlink libexec/"share/completions/harmus.zsh" => "_harmus"
    fish_completion.install_symlink libexec/"share/completions/harmus.fish"
    pkgshare.install_symlink libexec/"share/licenses/harmus-LICENSE"
  end

  def caveats
    <<~EOS
      Run `harmus doctor` to verify the installation and pick a model.

      Harmus detects that it lives in Homebrew's Cellar and never writes into
      it, so updates come from Homebrew, not from the built-in updater:

        brew upgrade harmus

      Your configuration and sessions in `~/.harmus` are never touched by
      `brew upgrade harmus` or `brew uninstall harmus`.

      Linux note: the prebuilt engine requires glibc 2.31 or newer.
    EOS
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/harmus --version")
    assert_match version.to_s, shell_output("#{bin}/harmus-core version")
    assert_match version.to_s, shell_output("#{bin}/harmus-tui version")
  end
end
