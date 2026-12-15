//! Decode the prelude's grouped report and restore emission order when present.
use crate::{Call, Error, Event, Output, Value};
use Error::InvalidReport;

// The host exposes one report code for malformed JSON and invalid field shapes.
impl From<serde_json::Error> for Error {
    fn from(_: serde_json::Error) -> Self {
        InvalidReport
    }
}

fn string(value: &Value) -> Result<&str, Error> {
    value.as_str().ok_or(InvalidReport)
}

fn number(value: &Value) -> Result<u32, Error> {
    value
        .as_u64()
        .and_then(|n| n.try_into().ok())
        .ok_or(InvalidReport)
}

fn nested(value: &Value) -> Result<Value, Error> {
    Ok(serde_json::from_str(string(value)?)?)
}

fn call(value: &Value) -> Result<Event, Error> {
    let id = number(&value["id"])?;
    if value["timer"] == true {
        let Ok(delay_ms) = string(&value["input"])?.parse::<u32>() else {
            return Err(Error::TimerLimit);
        };
        return Ok(Event::Call(Call::Timer { id, delay_ms }));
    }
    Ok(Event::Call(Call::Tool {
        id,
        tool: string(&value["tool"])?.into(),
        input: nested(&value["input"])?,
        omitted: value["omitted"] == true,
    }))
}

fn output(value: &Value) -> Result<Event, Error> {
    Ok(Event::Output(match string(&value["type"])? {
        "text" => Output::Text(string(&value["text"])?.into()),
        "image" => Output::Image {
            data_url: string(&value["image_url"])?.into(),
            detail: string(&value["detail"])?.into(),
        },
        _ => return Err(InvalidReport),
    }))
}

fn group(value: Option<&Value>) -> Result<std::slice::Iter<'_, Value>, Error> {
    match value {
        Some(Value::Array(items)) => Ok(items.iter()),
        None => Ok([].iter()),
        _ => Err(InvalidReport),
    }
}

pub(crate) fn decode(bytes: &[u8], events: &mut Vec<Event>) -> Result<Option<String>, Error> {
    if bytes.starts_with(b"[") {
        let event = if bytes.get(1) == Some(&b'"') {
            let (key, value) = serde_json::from_slice(bytes)?;
            Event::Store { key, value }
        } else {
            let (id, tool, input) = serde_json::from_slice(bytes)?;
            Event::Call(Call::Tool {
                id,
                tool,
                input,
                omitted: false,
            })
        };
        events.push(event);
        return Ok(None);
    }
    let data: Value = serde_json::from_slice(bytes)?;
    let data = data.as_object().ok_or(InvalidReport)?;
    let error = data
        .get("error")
        .map(string)
        .transpose()?
        .map(str::to_owned);
    let mut calls = group(data.get("calls"))?;
    let mut outputs = group(data.get("output"))?;
    let mut stores = group(data.get("stores"))?;
    let mut cleared = group(data.get("cleared"))?;
    let mut messages = group(data.get("messages"))?;
    let fallback;
    let order = if let Some(order) = data.get("order") {
        string(order)?
    } else {
        fallback = "c".repeat(calls.len())
            + &"o".repeat(outputs.len())
            + &"s".repeat(stores.len())
            + &"t".repeat(cleared.len())
            + &"m".repeat(messages.len())
            + if data.get("yield").and_then(Value::as_bool) == Some(true) {
                "y"
            } else {
                ""
            };
        &fallback
    };
    for kind in order.bytes() {
        events.push(match kind {
            b'c' => call(calls.next().ok_or(InvalidReport)?)?,
            b'o' => output(outputs.next().ok_or(InvalidReport)?)?,
            b's' => {
                let store = stores.next().ok_or(InvalidReport)?;
                Event::Store {
                    key: string(&store["key"])?.into(),
                    value: nested(&store["value"])?,
                }
            }
            b't' => Event::Cleared(number(cleared.next().ok_or(InvalidReport)?)?),
            b'm' => {
                let message = messages.next().ok_or(InvalidReport)?;
                Event::Message {
                    name: string(&message["name"])?.into(),
                    data: nested(&message["data"])?,
                }
            }
            b'y' => Event::Yield,
            _ => return Err(InvalidReport),
        });
    }
    if calls.len() + outputs.len() + stores.len() + cleared.len() + messages.len() != 0 {
        return Err(InvalidReport);
    }
    Ok(error)
}
