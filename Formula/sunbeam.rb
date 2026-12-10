class Sunbeam < Formula
  desc "Compile TypeScript, JavaScript, and npm packages to genuine Erlang/OTP BEAM bytecode"
  homepage "https://ifharry.github.io/sunbeam/"
  version "0.2.0"
  license "MIT"

  depends_on "erlang"

  on_macos do
    if Hardware::CPU.arm?
      url "https://github.com/ifharry/sunbeam/releases/download/v0.2.0/sunbeam-v0.2.0-aarch64-apple-darwin.tar.gz"
      sha256 "b1bf7e8f36bfefd9e583cc1a26dd5668caf5986c6db6aeebe53f53f6271260b9"
    else
      url "https://github.com/ifharry/sunbeam/releases/download/v0.2.0/sunbeam-v0.2.0-x86_64-apple-darwin.tar.gz"
      sha256 "086ebcc5287da492d8b4739a2afaf610d92e6474e7928c5c0b27a0e67f819f86"
    end
  end

  on_linux do
    if Hardware::CPU.arm?
      url "https://github.com/ifharry/sunbeam/releases/download/v0.2.0/sunbeam-v0.2.0-aarch64-unknown-linux-gnu.tar.gz"
      sha256 "5804504d0ac2d79e795221e7430869e9b6ade6aa6547dbf5aad74687dac41685"
    else
      url "https://github.com/ifharry/sunbeam/releases/download/v0.2.0/sunbeam-v0.2.0-x86_64-unknown-linux-gnu.tar.gz"
      sha256 "3f81d76ad44b449d965463e08ea7f5e1505170e7238618e13132aad1abd669c3"
    end
  end

  def install
    bin.install "bin/sb"
    bin.install_symlink "sb" => "sunbeam"
    pkgshare.install Dir["share/sunbeam/*"]
  end

  def caveats
    <<~EOS
      Get started with a new TypeScript on BEAM project:
        sb init my-app && cd my-app
        sb src/index.ts

      Both `sb` and `sunbeam` invoke the CLI.

      Documentation:
        https://ifharry.github.io/sunbeam/
    EOS
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/sb --version")
    assert_match version.to_s, shell_output("#{bin}/sunbeam --version")
    (testpath/"hello.ts").write <<~TS
      import { defineServer } from "sunbeam";
      const Counter = defineServer({
        init: (n: number) => n,
        calls: { inc: (n, by: number) => [n + by, n + by] },
      });
      const c = Counter.startLink(10);
      console.log(c.inc(5));
      c.stop();
    TS
    assert_equal "15\n", shell_output("#{bin}/sb #{testpath}/hello.ts")
  end
end
