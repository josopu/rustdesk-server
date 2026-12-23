// RustDesk's signed TCP setup for the native rendezvous endpoint.
// Keep the writer state with the sink: it can move into tcp_punch.
use hbb_common::tcp::Encrypt;
use sodiumoxide::crypto::box_;

type SecureWriter = (TcpStreamSink, Option<Encrypt>);

async fn negotiate(
    writer: &mut TcpStreamSink,
    server: &sign::SecretKey,
) -> ResultType<box_::SecretKey> {
    let (public, secret) = box_::gen_keypair();
    let mut hello = RendezvousMessage::new();
    hello.set_key_exchange(KeyExchange {
        keys: vec![Bytes::from(sign::sign(public.as_ref(), server))],
        ..Default::default()
    });
    timeout(5000, writer.send(Bytes::from(hello.write_to_bytes()?))).await??;
    Ok(secret)
}

enum FirstFrame {
    // Older signed-out clients send a normal rendezvous request first.
    Plain,
    Secure(Encrypt, Encrypt),
}

fn first_frame(bytes: &[u8], secret: &box_::SecretKey) -> ResultType<FirstFrame> {
    match RendezvousMessage::parse_from_bytes(bytes)?.union {
        Some(rendezvous_message::Union::KeyExchange(exchange)) => {
            let [public, wrapped] = exchange.keys.as_slice() else {
                bail!("Invalid client key exchange");
            };
            let key = Encrypt::decode(wrapped, public, secret)?;
            Ok(FirstFrame::Secure(Encrypt::new(key.clone()), Encrypt::new(key)))
        }
        Some(rendezvous_message::Union::PunchHoleRequest(request)) if !request.token.is_empty() => {
            bail!("Account login requires secure transport");
        }
        Some(rendezvous_message::Union::RequestRelay(request)) if !request.token.is_empty() => {
            bail!("Relay login requires secure transport");
        }
        _ => Ok(FirstFrame::Plain),
    }
}

// Match upstream's credential boundary even on releases whose protobuf
// schema predates control_permissions. Do not copy unknown fields either.
fn clean_relay(input: RequestRelay) -> RequestRelay {
    RequestRelay {
        id: input.id,
        uuid: input.uuid,
        relay_server: input.relay_server,
        secure: input.secure,
        licence_key: input.licence_key,
        conn_type: input.conn_type,
        ..Default::default()
    }
}

#[cfg(test)]
mod signed_in_tests {
    use super::*;
    use sodiumoxide::crypto::secretbox;

    #[test]
    fn relay_does_not_forward_account_data_or_unknown_fields() {
        let input = RequestRelay {
            id: "test-target".into(),
            uuid: "test-session".into(),
            token: "synthetic-only".into(),
            secure: true,
            ..Default::default()
        };
        let mut bytes = input.write_to_bytes().unwrap();
        bytes.extend([0xf8, 0x07, 0x01]); // unknown field 127
        let actual = clean_relay(RequestRelay::parse_from_bytes(&bytes).unwrap());
        assert_eq!(actual, RequestRelay {
            id: input.id, uuid: input.uuid, secure: true, ..Default::default()
        });
    }

    #[test]
    fn client_exchange_and_bidirectional_frames() {
        sodiumoxide::init().unwrap();
        let (server, secret) = box_::gen_keypair();
        let (client, client_secret) = box_::gen_keypair();
        let key = secretbox::gen_key();
        let wrapped = box_::seal(key.as_ref(), &box_::Nonce([0; box_::NONCEBYTES]), &server, &client_secret);
        let mut reply = RendezvousMessage::new();
        reply.set_key_exchange(KeyExchange {
            keys: vec![Bytes::copy_from_slice(client.as_ref()), Bytes::from(wrapped)],
            ..Default::default()
        });
        let FirstFrame::Secure(mut reader, mut writer) =
            first_frame(&reply.write_to_bytes().unwrap(), &secret).unwrap() else { panic!() };
        let mut peer = Encrypt::new(key);
        for data in [b"request one", b"request two"] {
            let mut input = BytesMut::from(peer.enc(data).as_slice());
            reader.dec(&mut input).unwrap();
            assert_eq!(input.as_ref(), data);
            let mut output = BytesMut::from(writer.enc(b"response").as_slice());
            peer.dec(&mut output).unwrap();
            assert_eq!(output.as_ref(), b"response");
        }
    }

    #[test]
    fn invalid_exchange_is_terminal_and_legacy_requests_still_work() {
        let (_, secret) = box_::gen_keypair();
        let mut m = RendezvousMessage::new();
        m.set_key_exchange(KeyExchange::default());
        assert!(first_frame(&m.write_to_bytes().unwrap(), &secret).is_err());
        m.set_key_exchange(KeyExchange { keys: vec![Bytes::new(), Bytes::new()], ..Default::default() });
        assert!(first_frame(&m.write_to_bytes().unwrap(), &secret).is_err());
        m.set_punch_hole_request(PunchHoleRequest::default());
        assert!(matches!(first_frame(&m.write_to_bytes().unwrap(), &secret), Ok(FirstFrame::Plain)));
        m.set_punch_hole_request(PunchHoleRequest {token: "test".into(), ..Default::default()});
        assert!(first_frame(&m.write_to_bytes().unwrap(), &secret).is_err());
    }
}
