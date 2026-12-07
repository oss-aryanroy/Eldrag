package example;

import org.junit.Assert;
import org.junit.Test;

public class MainTest {
    @Test
    public void payloadContainsGreetingAndProperties() {
        String json = Main.buildPayload("Zig");
        Assert.assertTrue(json.contains("\"Hello, Zig!\""));
        Assert.assertTrue(json.contains("Eldrag Java Simple"));
    }
}
