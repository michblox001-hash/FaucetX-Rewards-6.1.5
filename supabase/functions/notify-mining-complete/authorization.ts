const encoder = new TextEncoder();

export function hasValidCronAuthorization(
  authorization: string | null,
  expectedSecret: string | undefined,
): boolean {
  if (
    !expectedSecret?.trim() ||
    expectedSecret.length > 4096 ||
    !authorization?.startsWith("Bearer ")
  ) {
    return false;
  }

  const provided = encoder.encode(authorization.slice(7));
  const expected = encoder.encode(expectedSecret);
  if (provided.length === 0 || provided.length !== expected.length) return false;

  let difference = 0;
  for (let index = 0; index < expected.length; index += 1) {
    difference |= provided[index] ^ expected[index];
  }
  return difference === 0;
}
