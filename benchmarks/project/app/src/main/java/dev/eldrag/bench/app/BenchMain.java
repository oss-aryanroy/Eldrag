package dev.eldrag.bench.app;

import com.google.gson.Gson;
import dev.eldrag.bench.service.Service12;
import java.util.LinkedHashMap;
import java.util.Map;

public class BenchMain {
    public static String execute(String target) {
        Map<String, Object> report = new LinkedHashMap<>();
        report.put("target", target);
        report.put("kt1", AppKt01.INSTANCE.runPart(target));
        report.put("kt5", AppKt05.INSTANCE.runPart(target));
        report.put("java2", AppJava02.describe(target));
        report.put("java5", AppJava05.describe(target));
        report.put("svc12", new Service12().summarize(target));
        return new Gson().toJson(report);
    }

    public static void main(String[] args) {
        String target = args.length > 0 ? args[0] : "benchmark";
        System.out.println(execute(target));
    }
}
