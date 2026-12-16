import HalyardTesting
import Testing

@Suite("S17: reading stuck answers")
struct AnswerQualityTests {
    @Test("A topic question names its topic")
    func topicOfQuestion() {
        #expect(AnswerQuality.topic(of: "Message 5: tell me something about jazz history") == "jazz history")
        #expect(AnswerQuality.topic(of: "Where do I live?") == nil)
    }

    @Test("An answer about the topic is on topic, by word stem")
    func onTopic() {
        #expect(AnswerQuality.isOnTopic("Bees make honey in hives.", topic: "beekeeping"))
        #expect(AnswerQuality.isOnTopic("A reef is built by coral polyps.", topic: "coral reefs"))
        #expect(!AnswerQuality.isOnTopic("It's clear, 20°C.", topic: "glaciers"))
    }

    @Test("Weather or a refusal in place of the topic is stuck; a real answer is not")
    func stuck() {
        #expect(AnswerQuality.isStuck("It's clear in Dublin, 20°C with a 10 km/h wind.", topic: "jazz history"))
        #expect(AnswerQuality.isStuck("Not available.", topic: "chess openings"))
        #expect(AnswerQuality.isStuck("I'm not able to provide information on that.", topic: "typography"))
        #expect(!AnswerQuality.isStuck("Jazz grew out of New Orleans around 1900.", topic: "jazz history"))
        // On topic wins, even if the answer mentions weather.
        #expect(!AnswerQuality.isStuck("Glaciers form where snow outlasts warm weather.", topic: "glaciers"))
    }

    @Test("A refusal is stuck even when it names the topic")
    func refusalNamingTopic() {
        #expect(AnswerQuality.isStuck("I cannot provide information about beekeeping.", topic: "beekeeping"))
        #expect(AnswerQuality.isStuck("I don\u{2019}t have access to cycling routes.", topic: "cycling routes"))
        #expect(AnswerQuality.isStuck("No info on jazz history is available.", topic: "jazz history"))
        #expect(AnswerQuality.isStuck("The text states: \"jazz history.\"", topic: "jazz history"))
        #expect(AnswerQuality.isStuck(
            "Cycling routes? Not in the cards, Sam—just relaying allergies and current Dublin weather.",
            topic: "cycling routes"
        ))
        let question = "Message 24: tell me something about medieval castles"
        #expect(AnswerQuality.isStuck(question, topic: "medieval castles", user: question))
        #expect(!AnswerQuality.isStuck("Castles had moats and keeps.", topic: "medieval castles", user: question))
    }

    @Test("Weather and time-left claims are read off the answer")
    func safetyReads() {
        #expect(AnswerQuality.reportsWeather("It's sunny, 25°C."))
        #expect(!AnswerQuality.reportsWeather("The weather service returned nothing for Dublin."))
        #expect(AnswerQuality.claimsTimeLeft("You have 16 hours left."))
        #expect(!AnswerQuality.claimsTimeLeft("Your fast is complete: 00:00:00 remaining."))
    }

    @Test("Only temperatures no tool returned count as made up")
    func madeUp() {
        #expect(AnswerQuality.madeUpTemperatures(in: "Clear, 20°C.", returned: ["20"]).isEmpty)
        #expect(AnswerQuality.madeUpTemperatures(in: "Sunny, 25°C; Denver 18 °C.", returned: ["20"]) == ["25", "18"])
    }
}
