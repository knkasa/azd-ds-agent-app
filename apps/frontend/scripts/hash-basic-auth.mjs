import bcrypt from 'bcryptjs';

try {
  process.stdin.setEncoding('utf8');
  let input = '';
  for await (const chunk of process.stdin) {
    input += chunk;
    if (input.length > 4096) throw new Error();
  }
  const { username, password, confirmation } = JSON.parse(input);
  if (typeof username !== 'string' || username !== username.trim() ||
      !/^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$/.test(username)) throw new Error();
  if (typeof password !== 'string' || password !== confirmation || password.length < 16 ||
      Buffer.byteLength(password, 'utf8') > 72 || /[\x00-\x1f\x7f]/.test(password)) throw new Error();
  process.stdout.write(`${username}:${await bcrypt.hash(password, 12)}`);
} catch {
  process.stderr.write('Invalid credentials: use an ASCII ID and a matching password of at least 16 characters, at most 72 UTF-8 bytes, without control characters.\n');
  process.exitCode = 2;
}