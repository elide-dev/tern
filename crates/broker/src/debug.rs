use elide_project_session::DebugSnapshot;
use serde_json::Value;

const MAX_AGENT_BYTES: usize = 512 * 1024;

pub fn compact(snapshot: DebugSnapshot) -> Result<Value, String> {
  let mut value = serde_json::to_value(snapshot).map_err(|error| error.to_string())?;
  loop {
    if serde_json::to_vec(&value).map_err(|error| error.to_string())?.len() <= MAX_AGENT_BYTES {
      return Ok(value);
    }
    let debug = &mut value["debug"];
    let largest = ["output", "variables", "frames", "scopes", "breakpoints"]
      .into_iter()
      .filter(|key| debug[*key].as_array().is_some_and(|array| !array.is_empty()))
      .max_by_key(|key| serde_json::to_vec(&debug[*key]).map_or(0, |bytes| bytes.len()));
    let Some(key) = largest else {
      // The paused frame's locals go last: halved, and marked so readers know values are missing.
      if let Some(variables) = debug
        .get_mut("locals")
        .and_then(|locals| locals.get_mut("variables"))
        .and_then(Value::as_array_mut)
        .filter(|variables| !variables.is_empty())
      {
        variables.truncate(variables.len() / 2);
        debug["locals"]["truncated"] = Value::Bool(true);
        debug["truncated"] = Value::Bool(true);
        continue;
      }
      return Err("Debugger metadata exceeds the agent response limit".into());
    };
    let array = debug[key].as_array_mut().expect("array selected above");
    array.truncate(array.len() / 2);
    debug["truncated"] = Value::Bool(true);
  }
}

#[cfg(test)]
mod tests {
  use super::*;
  use elide_project_session::debug::{Capabilities, Local, Locals, Mode, Snapshot, State};

  fn stopped(output: Vec<String>, locals: Option<Locals>) -> DebugSnapshot {
    DebugSnapshot {
      debug: Snapshot {
        generation: "generation".into(),
        subject: "script.py".into(),
        mode: Mode::Run,
        revision: 4,
        state: State::Stopped,
        stop_epoch: 7,
        reason: Some("breakpoint".into()),
        thread_id: Some(1),
        frames: vec![],
        scopes: vec![],
        variables: vec![],
        locals,
        selected_frame: Some(1),
        selected_reference: None,
        breakpoints: vec![],
        output,
        error: None,
        pending: false,
        last_command: None,
        truncated: false,
        capabilities: Capabilities::default(),
      },
      controls: false,
      controller: "another attachment".into(),
      grace_seconds: None,
    }
  }

  #[test]
  fn oversized_locals_are_halved_and_marked_after_everything_else() {
    let variables = (0..100)
      .map(|index| Local {
        name: format!("v{index}"),
        value: "x".repeat(1024 * 6),
        type_name: Some("string".into()),
        scope: "Local".into(),
        start_line: Some(1),
        end_line: Some(9),
      })
      .collect();
    let locals = Locals {
      stop_epoch: 7,
      frame: 1,
      path: Some("/p/a.mjs".into()),
      line: 3,
      truncated: false,
      variables,
    };
    let value = compact(stopped(vec!["x".into(); 4], Some(locals))).unwrap();
    assert!(serde_json::to_vec(&value).unwrap().len() <= MAX_AGENT_BYTES);
    let locals = &value["debug"]["locals"];
    let kept = locals["variables"].as_array().unwrap().len();
    assert!(kept > 0 && kept < 100, "{kept}");
    assert_eq!(locals["truncated"], true);
    assert_eq!(locals["stop_epoch"], 7);
    assert_eq!(locals["frame"], 1);
    assert_eq!(value["debug"]["truncated"], true);
    assert!(value["debug"]["output"].as_array().unwrap().is_empty());
  }

  #[test]
  fn absent_locals_stay_absent() {
    let value = compact(stopped(vec!["\u{1}".repeat(1024); 600], None)).unwrap();
    assert!(value["debug"]["locals"].is_null());
  }

  #[test]
  fn bounded_agent_reads_keep_stop_identity_and_mark_omitted_data() {
    let snapshot = DebugSnapshot {
      debug: Snapshot {
        generation: "generation".into(),
        subject: "script.py".into(),
        mode: Mode::Run,
        revision: 4,
        state: State::Stopped,
        stop_epoch: 7,
        reason: Some("breakpoint".into()),
        thread_id: Some(1),
        frames: vec![],
        scopes: vec![],
        variables: vec![],
        locals: None,
        selected_frame: None,
        selected_reference: None,
        breakpoints: vec![],
        output: vec!["\u{1}".repeat(1024); 128],
        error: None,
        pending: false,
        last_command: None,
        truncated: false,
        capabilities: Capabilities::default(),
      },
      controls: false,
      controller: "another attachment".into(),
      grace_seconds: None,
    };
    let value = compact(snapshot).unwrap();
    assert!(serde_json::to_vec(&value).unwrap().len() <= MAX_AGENT_BYTES);
    assert_eq!(value["debug"]["generation"], "generation");
    assert_eq!(value["debug"]["stop_epoch"], 7);
    assert_eq!(value["debug"]["truncated"], true);
    assert_eq!(value["controls"], false);
    assert!(!value["debug"]["output"].as_array().unwrap().is_empty());
  }
}
