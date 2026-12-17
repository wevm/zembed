//! Observe session events through listeners and turn hooks.
#[path = "support.test.rs"]
mod support;

use std::sync::{Arc, Mutex, PoisonError};
use support::wait;
use zembed::{Event, ExecOptions, Sandbox};

#[test]
fn session_listeners_detach_and_release_captures() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    let mut session = sandbox.js.new_session()?;
    let (send, recv) = std::sync::mpsc::sync_channel(6);
    let observe = |tag| {
        let send = send.clone();
        move |event: &Event| {
            assert!(
                send.try_send((tag, matches!(event, Event::Output(_))))
                    .is_ok()
            );
        }
    };
    let first = session.on(zembed::EventKind::Text, observe('a'));
    let second = session.on(zembed::EventKind::All, observe('b'));
    wait(session.exec_with(
        "store('x', 1); text(2)",
        ExecOptions::default().on_event(observe('c')),
    ))?;
    drop(first);
    wait(session.exec("text(3)"))?;
    drop(send);
    drop(session);
    assert_eq!(
        recv.try_iter().collect::<Vec<_>>(),
        [
            ('b', false),
            ('c', false),
            ('a', true),
            ('b', true),
            ('c', true),
            ('b', true),
        ]
    );
    assert_eq!(
        recv.try_recv(),
        Err(std::sync::mpsc::TryRecvError::Disconnected)
    );
    drop(second);
    Ok(())
}

/// The turn below emits one event of each kind, in this order, with these ids.
fn one_event_per_kind() -> Vec<(zembed::EventKind, Event)> {
    use zembed::{Call, EventKind, Log, LogLevel, Output, json};
    vec![
        (
            EventKind::Image,
            Event::Output(Output::Image {
                data_url: "data:image/png;base64,AA==".into(),
                detail: "high".into(),
            }),
        ),
        (
            EventKind::Audio,
            Event::Output(Output::Audio {
                data_url: "data:audio/wav;base64,AA==".into(),
            }),
        ),
        (
            EventKind::Log,
            Event::Log(Log {
                level: LogLevel::Info,
                text: "i 1".into(),
            }),
        ),
        (EventKind::Notice, Event::Notice("n".into())),
        (
            EventKind::Store,
            Event::Store {
                key: "k".into(),
                value: json!(1),
            },
        ),
        (
            EventKind::Message,
            Event::Message {
                name: "m".into(),
                data: json!(null),
            },
        ),
        (EventKind::Yield, Event::Yield),
        (
            EventKind::Timer,
            Event::Call(Call::Timer { id: 1, delay_ms: 5 }),
        ),
        (EventKind::TimerCleared, Event::Cleared(1)),
        (
            EventKind::Tool,
            Event::Call(Call::Tool {
                id: 2,
                tool: "market.echo".into(),
                input: json!(2),
                omitted: false,
                operation_id: String::new(),
            }),
        ),
        (EventKind::Text, Event::Output(Output::Text("2".into()))),
    ]
}

#[test]
fn each_listener_sees_only_its_kind() -> Result<(), Box<dyn std::error::Error>> {
    use zembed::{EventKind, sandbox};
    let sandbox = Sandbox::with_tool(
        sandbox::tool("market").action("echo", |_, input| async move { Ok(input) }),
    )?;
    let mut session = sandbox.js.new_session()?;
    let seen = Arc::new(Mutex::new(Vec::new()));
    let kinds = [
        EventKind::Image,
        EventKind::Audio,
        EventKind::Log,
        EventKind::Notice,
        EventKind::Message,
        EventKind::Store,
        EventKind::Text,
        EventKind::Timer,
        EventKind::TimerCleared,
        EventKind::Tool,
        EventKind::Yield,
    ];
    let guards: Vec<_> = kinds
        .into_iter()
        .map(|kind| {
            let seen = Arc::clone(&seen);
            session.on(kind, move |event| {
                seen.lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .push((kind, event.clone()));
            })
        })
        .collect();
    wait(session.exec(
        "import * as cell from 'zembed:cell'
        image('data:image/png;base64,AA=='); audio('data:audio/wav;base64,AA==')
        console.info('i', 1); notify('n'); store('k', 1); cell.emit('m'); yield_control()
        const t = setTimeout(() => {}, 5); clearTimeout(t)
        text(await tools.market.echo(2))",
    ))?;
    drop(guards);
    let seen = seen.lock().unwrap_or_else(PoisonError::into_inner).clone();
    assert_eq!(seen, one_event_per_kind());
    Ok(())
}

#[test]
fn a_listener_can_detach_a_later_listener() -> Result<(), Box<dyn std::error::Error>> {
    use zembed::EventKind;
    let sandbox = Sandbox::new()?;
    let mut session = sandbox.js.new_session()?;
    let later = Arc::new(Mutex::new(None));
    let detach = Arc::clone(&later);
    let first = session.on(EventKind::Text, move |_| {
        drop(detach.lock().unwrap_or_else(PoisonError::into_inner).take());
    });
    let (send, recv) = std::sync::mpsc::sync_channel(2);
    let second = session.on(EventKind::Text, move |event| {
        assert!(send.try_send(event.clone()).is_ok());
    });
    *later.lock().unwrap_or_else(PoisonError::into_inner) = Some(second);
    // A third listener drops its own guard, so it observes only the first event.
    let own = Arc::new(Mutex::new(None));
    let held = Arc::clone(&own);
    let (count, counted) = std::sync::mpsc::sync_channel(2);
    let third = session.on(EventKind::Text, move |_| {
        assert!(count.try_send(()).is_ok());
        drop(held.lock().unwrap_or_else(PoisonError::into_inner).take());
    });
    *own.lock().unwrap_or_else(PoisonError::into_inner) = Some(third);
    wait(session.exec("text(1); text(2)"))?;
    // The first listener removed the second before the event reached it.
    assert_eq!(
        recv.try_recv(),
        Err(std::sync::mpsc::TryRecvError::Disconnected)
    );
    assert_eq!(counted.try_iter().count(), 1);
    assert_eq!(
        counted.try_recv(),
        Err(std::sync::mpsc::TryRecvError::Disconnected)
    );
    drop(first);
    Ok(())
}
