"""An absent expected-error channel with an uninhabited required field."""


@fieldwise_init
struct Infallible(TrivialRegisterPassable):
    var _never: Never
