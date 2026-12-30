package wti.ai.workflow;

import com.google.gson.*;
import com.google.gson.stream.JsonReader;
import com.google.gson.stream.JsonToken;
import java.io.*;
import java.math.BigDecimal;

/** One bounded JSON message per line, never logging or reflecting rejected input. */
final class JsonFrame {
    static final int MAX_CHARS = 16_384;
    private static final int MAX_DEPTH = 24;

    static String next(Reader in) throws IOException {
        StringBuilder line = new StringBuilder();
        for (int c; (c = in.read()) != -1;) {
            if (c == '\n') return line.toString();
            if (line.length() < MAX_CHARS + 1) line.append((char) c);
        }
        return line.isEmpty() ? null : line.toString();
    }

    static JsonElement parse(String line) throws IOException {
        // Gson also accepts mixed-case keywords and escaped apostrophes in strict mode.
        boolean quoted = false;
        boolean escaped = false;
        for (int i = 0; i < line.length(); i++) {
            char ch = line.charAt(i);
            if (quoted && (ch < 0x20 || (escaped && ch == '\''))) throw new IOException();
            if (!quoted && ch >= 'A' && ch <= 'Z') {
                // An uppercase E can introduce a numeric exponent, as in 1.5E+2.
                if (ch != 'E' || i == 0 || !Character.isDigit(line.charAt(i - 1))) throw new IOException();
            }
            if (ch == '"' && !escaped) quoted = !quoted;
            escaped = !escaped && ch == '\\';
        }
        try (JsonReader input = new JsonReader(new StringReader(line))) {
            input.setLenient(false);
            JsonElement value = parse(input, 0);
            if (input.peek() != JsonToken.END_DOCUMENT) throw new IOException();
            return value;
        }
    }

    private static JsonElement parse(JsonReader input, int depth) throws IOException {
        if (depth > MAX_DEPTH) throw new IOException();
        return switch (input.peek()) {
            case BEGIN_OBJECT -> {
                input.beginObject();
                JsonObject object = new JsonObject();
                while (input.hasNext()) {
                    String key = input.nextName();
                    if (object.has(key)) throw new IOException();
                    object.add(key, parse(input, depth + 1));
                }
                input.endObject();
                yield object;
            }
            case BEGIN_ARRAY -> {
                input.beginArray();
                JsonArray array = new JsonArray();
                while (input.hasNext()) array.add(parse(input, depth + 1));
                input.endArray();
                yield array;
            }
            case STRING -> new JsonPrimitive(input.nextString());
            case NUMBER -> {
                String token = input.nextString();
                if (token.length() > 128) throw new IOException();
                BigDecimal number = new BigDecimal(token);
                if (number.scale() < -1024 || number.scale() > 1024) throw new IOException();
                yield new JsonPrimitive(number);
            }
            case BOOLEAN -> new JsonPrimitive(input.nextBoolean());
            case NULL -> {
                input.nextNull();
                yield JsonNull.INSTANCE;
            }
            default -> throw new IOException();
        };
    }
}
