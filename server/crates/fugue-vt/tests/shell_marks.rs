//! What a shell integration says of its commands (OSC 133): a prompt starts, a command starts,
//! it is over.
use fugue_vt::HeadlessTerminal;

#[test]
fn each_mark_of_a_shell_integration_is_reported_with_the_output_it_came_in() {
    let mut t = HeadlessTerminal::new(40, 8, 1024 * 1024).unwrap();
    let mut marks = |bytes: &[u8]| {
        let e = t.write(bytes);
        (e.prompt_started, e.command_started, e.command_ended)
    };
    assert_eq!(marks(b"\x1b]133;A;redraw=1;cl=line\x07% "), (true, false, false));
    assert_eq!(marks(b"acme\r\n"), (false, false, false));
    assert_eq!(marks(b"\x1b]133;C\x07"), (false, true, false));
    assert_eq!(marks(b"zsh: command not found: acme\r\n\x1b]133;D;127\x07"), (false, false, true));
    assert_eq!(marks(b"\x1b]133;A\x1b\\% "), (true, false, false));
    assert_eq!(marks(b"\x1b]133;C\x07x\r\n\x1b]133;D;0\x07\x1b]133;A\x07% "), (true, true, true));
}
