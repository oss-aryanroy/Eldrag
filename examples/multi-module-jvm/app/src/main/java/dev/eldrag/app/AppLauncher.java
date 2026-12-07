package dev.eldrag.app;

import com.google.gson.Gson;
import dev.eldrag.core.Formatter;
import dev.eldrag.kit.MessageService;
import java.util.LinkedHashMap;
import java.util.Map;

public class AppLauncher {
    public static String render(String user) {
        MessageService service = new MessageService();
        String composed = service.compose(user);
        String direct = Formatter.tag("app", GreetingHelperKt.makeBanner(composed));

        Map<String, String> out = new LinkedHashMap<>();
        out.put("status", "ok");
        out.put("message", direct);
        return new Gson().toJson(out);
    }

    public static void main(String[] args) {
        String user = args.length > 0 ? args[0] : "zig";
        System.out.println(render(user));
    }
}
