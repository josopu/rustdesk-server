"""Integrate with an exact upstream source layout or fail the build."""
from pathlib import Path
import shutil
import sys

root = Path(sys.argv[1])
path = root / 'src/rendezvous_server.rs'
source = path.read_text(encoding="utf-8")

if 'KeyExchange' in source or 'set_key_exchange' in source:
    raise SystemExit("Native exchange support detected; review before applying the overlay")


def replace(old, new):
    global source
    if source.count(old) != 1:
        raise SystemExit(f'Expected exactly one occurrence of {old!r}; review upstream changes')
    source = source.replace(old, new)

replace('enum Sink {\n    TcpStream(TcpStreamSink),',
        'include!("signed_in.rs");\n\nenum Sink {\n    TcpStream(SecureWriter),')
replace('''Sink::TcpStream(s) => {
                        allow_err!(s.send(Bytes::from(bytes)).await);''',
        '''Sink::TcpStream((s, cipher)) => {
                        let frame = match cipher {
                            Some(enc) => enc.enc(&bytes),
                            None => bytes,
                        };
                        allow_err!(s.send(Bytes::from(frame)).await);''')
replace('''sink = Some(Sink::TcpStream(a));
            while let Ok(Some(Ok(bytes))) = timeout(30_000, b.next()).await {''',
        '''let mut writer = a;
            let mut pending = match self.inner.sk.as_ref() {
                Some(key) => Some(negotiate(&mut writer, key).await?),
                None => None,
            };
            sink = Some(Sink::TcpStream((writer, None)));
            let mut reader: Option<Encrypt> = None;
            while let Ok(Some(Ok(mut bytes))) = timeout(30_000, b.next()).await {
                if let Some(secret) = pending.take() {
                    if let FirstFrame::Secure(rx, tx) = first_frame(&bytes, &secret)? {
                        let Some(Sink::TcpStream((_, cipher))) = sink.as_mut() else { break };
                        *cipher = Some(tx);
                        reader = Some(rx);
                        continue;
                    }
                }
                if let Some(cipher) = reader.as_mut() {
                    if cipher.dec(&mut bytes).is_err() {
                        break;
                    }
                }''')
# Only forward the connection fields known to the stable server. Older
# protobuf versions may retain unrecognised client fields in special_fields.
for binding in ('mut rf', 'rf'):
    arm = f'Some(rendezvous_message::Union::RequestRelay({binding})) => {{'
    if arm in source:
        replace(arm, arm.replace('mut rf', 'rf') + '\n                    let mut rf = clean_relay(rf);')
        break
else:
    raise SystemExit('Relay dispatch changed; review token handling')
shutil.copyfile(Path(__file__).with_name('signed_in.rs'), path.with_name('signed_in.rs'))
path.write_text(source, encoding='utf-8')
