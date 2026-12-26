# Runs the PIN pad as systemd's password agent in a VM, on x86.
#
# The pad is built with -DHEADLESS: no panel and no touch, its keys come from
# a file. So this covers the agent's side of the protocol and nothing of the
# drawing: that a question is answered with what was typed, and that
# systemd-cryptsetup, which asks again after a wrong entry, opens a LUKS
# volume on the second one.
{
  pkgs,
  hardware,
}: let
  pad = pkgs.stdenv.mkDerivation {
    pname = "swtfb-pinpad-headless";
    version = "1";
    src = "${hardware}/eink/src";
    buildInputs = [pkgs.libxcrypt];
    dontConfigure = true;
    buildPhase = "$CC -O2 -DHEADLESS -o swtfb-pinpad swtfb-pinpad.c -lcrypt";
    installPhase = "install -Dm755 swtfb-pinpad $out/bin/swtfb-pinpad";
  };
in
  pkgs.testers.runNixOSTest {
    name = "ask-password";
    nodes.machine = {
      environment.systemPackages = [pad pkgs.cryptsetup];
      # The pad is the only agent: systemd's own would ask on the console,
      # which is where the test driver talks to the machine
      systemd.paths.systemd-ask-password-console.enable = false;
      systemd.paths.systemd-ask-password-wall.enable = false;
    };
    testScript = ''
      machine.wait_for_unit("multi-user.target")

      def pad(keys):
          machine.succeed(
              f"printf %s '{keys}' > /tmp/keys",
              "systemd-run --unit=pad -p StandardInput=file:/tmp/keys"
              " -E SWTFB_WIDTH=954 -E SWTFB_HEIGHT=1696 -E SWTFB_PINPAD_DEBUG=1"
              " ${pad}/bin/swtfb-pinpad --agent",
          )

      with subtest("a question gets what was typed, with backspace, at enter"):
          pad("12b34e")
          out = machine.succeed("systemd-ask-password --no-tty --timeout=60 PIN < /dev/null")
          assert out.strip() == "134", out
          machine.succeed("systemctl stop pad")

      with subtest("enter with nothing typed sends nothing"):
          pad("e")
          machine.fail("systemd-ask-password --no-tty --timeout=5 PIN < /dev/null")
          machine.succeed("systemctl stop pad")

      with subtest("a wrong entry is asked for again, and the right one opens the volume"):
          machine.succeed(
              "truncate -s 32M /tmp/disk",
              "printf 2580 | cryptsetup luksFormat -q --pbkdf pbkdf2 --key-file=- /tmp/disk",
          )
          pad("1111e2580e")
          machine.succeed(
              "systemd-run --wait --quiet --no-ask-password ${pkgs.systemd}/lib/systemd/systemd-cryptsetup attach padtest /tmp/disk - tries=2",
              "test -b /dev/mapper/padtest",
          )
          answers = machine.succeed("journalctl -u pad -o cat _SYSTEMD_INVOCATION_ID=$(systemctl show -p InvocationID --value pad) | grep -c answered").strip()
          assert answers == "2", answers
    '';
  }
