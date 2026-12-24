class ContactsTriage < Formula
  include Language::Python::Shebang

  desc "Swipe through your Mac contacts: text the live ones, delete the dead ones"
  homepage "https://github.com/koerschner/contacts-triage"
  url "https://github.com/koerschner/contacts-triage.git",
      tag:      "v0.2.0",
      revision: "8926348995c281531147d2fcc061e179ef31b761"
  

  depends_on :macos
  depends_on "python@3.15"

  def install
    libexec.install "triage.py", "index.html"
    rewrite_shebang detected_python_shebang, libexec/"triage.py"
    chmod 0755, libexec/"triage.py"
    bin.install_symlink libexec/"triage.py" => "contacts-triage"
    pkgshare.install "tests"
  end

  def caveats
    <<~EOS
      Give your terminal app Full Disk Access first (System Settings > Privacy & Security >
      Full Disk Access), because macOS protects Contacts and Messages. Then run:
        contacts-triage
    EOS
  end

  test do
    assert_match "contacts-triage #{version}", shell_output("#{bin}/contacts-triage --version")
    ENV["TRIAGE_BIN"] = bin/"contacts-triage"
    system formula_opt_bin("python@3.15")/"python3.15", "-m", "unittest", "discover", "-s", pkgshare/"tests", "-v"
  end
end
