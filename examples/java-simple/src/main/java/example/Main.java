package example;

import com.google.gson.Gson;
import com.google.gson.GsonBuilder;
import java.io.IOException;
import java.io.InputStream;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Properties;

public class Main {
    public static String buildPayload(String subject) {
        Properties props = new Properties();
        try (InputStream is = Main.class.getResourceAsStream("/app.properties")) {
            if (is != null) {
                props.load(is);
            }
        } catch (IOException ignored) {}

        Map<String, Object> data = new LinkedHashMap<>();
        data.put("app", props.getProperty("app.name", "java-simple"));
        data.put("tier", props.getProperty("app.tier", "native"));
        data.put("greeting", "Hello, " + subject + "!");
        Gson gson = new GsonBuilder().create();
        return gson.toJson(data);
    }

    public static void main(String[] args) {
        String who = args.length > 0 ? args[0] : "Eldrag";
        System.out.println(buildPayload(who));
    }
}
