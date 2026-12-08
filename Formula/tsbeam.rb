class Tsbeam < Formula
  desc "Compile TypeScript, JavaScript, and npm packages to genuine Erlang/OTP BEAM bytecode"
  homepage "https://ifharry.github.io/tsbeam/"
  version "0.1.0"
  license "MIT"

  depends_on "erlang"

  on_macos do
    if Hardware::CPU.arm?
      url "https://github.com/ifharry/tsbeam/releases/download/v0.1.0/tsbeam-v0.1.0-aarch64-apple-darwin.tar.gz"
      sha256 "717815e404094115ca4b202df4abed0cee61a763abf6e7eab516f62402c0f372"
    else
      url "https://github.com/ifharry/tsbeam/releases/download/v0.1.0/tsbeam-v0.1.0-x86_64-apple-darwin.tar.gz"
      sha256 "68e3acb80b84944bd61019d0b8a8fbde1cacf7e6c4dff9417e024feadc87f9b4"
    end
  end

  on_linux do
    if Hardware::CPU.arm?
      url "https://github.com/ifharry/tsbeam/releases/download/v0.1.0/tsbeam-v0.1.0-aarch64-unknown-linux-gnu.tar.gz"
      sha256 "407283cc6a2b2c3401d4ac096e4f4adba549686aecc5438ffee4d8a718085099"
    else
      url "https://github.com/ifharry/tsbeam/releases/download/v0.1.0/tsbeam-v0.1.0-x86_64-unknown-linux-gnu.tar.gz"
      sha256 "71ec138b6ef8ebe3ea6dc88a22b3d062a90db320ffc48156659dc535e42f0101"
    end
  end

  def install
    bin.install "bin/tsbeam"
    pkgshare.install Dir["share/tsbeam/*"]
  end

  def caveats
    <<~EOS
      Get started with a new TypeScript on BEAM project:
        tsbeam init my-app && cd my-app
        tsbeam src/index.ts

      Documentation:
        https://ifharry.github.io/tsbeam/
    EOS
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/tsbeam --version")
    (testpath/"hello.ts").write <<~TS
      const greet = (name: string): string => `hello ${name}`;
      console.log(greet("beam"));
    TS
    assert_equal "hello beam\n", shell_output("#{bin}/tsbeam #{testpath}/hello.ts")
  end
end
