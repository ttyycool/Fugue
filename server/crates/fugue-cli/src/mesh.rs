//! Local mesh administration. Never accept server secrets in command arguments.
use crate::{
    failure::{Failure, Result},
    framed,
    runner::{err, println_out, write_json},
    state_dir::Env,
};
use serde_json::{json, Value};
const HELP: &str = "fugue mesh list | enable [NAME] | disable
Discovery is automatic for saved HTTP(S) servers with tokens.
Use a listed loopback address with the destination's own token as a remote host.";

pub fn run(args: &[String], env: &Env) -> i32 {
    let args: Vec<_> = args
        .iter()
        .map(String::as_str)
        .filter(|s| *s != "--json")
        .collect();
    if matches!(&args[..], ["--help"] | ["help"] | ["-h"]) {
        println_out(HELP);
        return 0;
    }
    match call(&args, env) {
        Ok(value) => {
            write_json(&value, true);
            0
        }
        Err(e) => {
            err(&format!("{}\n", e.message));
            1
        }
    }
}

fn call(args: &[&str], env: &Env) -> Result<Value> {
    let (method, params) = match args {
        [] | ["list"] => ("mesh.list", json!({})),
        ["enable"] => ("mesh.enable", json!({})),
        ["enable", name] => ("mesh.enable", json!({"name":name})),
        ["disable"] => ("mesh.disable", json!({})),
        _ => return Err(Failure::new(HELP)),
    };
    framed::local_call(env, method, params)?
        .ok_or_else(|| Failure::new("fugue-server is not running"))
}
